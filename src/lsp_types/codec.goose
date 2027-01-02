// Read and re-encode LSP records using the field and enum definitions from
// helix-lsp-types. Inputs are borrowed. An unsuccessful conversion leaves
// the caller's output buffer unchanged.
namespace protocol;
import lsp.jsonrpc;
import lsp_types.schema;

fn scalar(tag: Tag, n: json::WireNode?, out: u8[>..]&) -> bool {
    match tag {
        Text => {
            let text, ok = json::as_string(n);
            if ok { json::format_string(out, text); }
            ok
        },
        Boolean => {
            let b, ok = json::as_bool(n);
            if ok { json::format_bool(out, b); }
            ok
        },
        Signed => integer(n, -2147483648, 2147483647, out),
        Unsigned => integer(n, 0, 4294967295, out),
        Json => { rpc::value(out, n); true },
        _ => false,
    }
}

fn integer(n: json::WireNode?, least: i64, most: i64, out: u8[>..]&) -> bool {
    let v, ok = json::as_i64(n);
    if !ok || v < least || v > most { return false; }
    format(out, v);
    true
}

// What is left of a record that shares its object or array with others.
struct Part { flatten: bool = false, offset: i64 = 0 }

recursive fn encode(tag: Tag, many: bool, n: json::WireNode?, out: u8[>..]&, depth: i64, part: Part = Part {}) -> bool {
    if n == null || depth >= 128 { return false; }
    if many { return encode_list(tag, n, out, depth); }
    for schema in TYPES {
        if schema.tag != tag { continue; }
        match schema.form {
            Record => { return encode_record(schema.fields, rpc::array(n), n, out, depth, part); },
            Object => { return encode_record(schema.fields, false, n, out, depth, part); },
            Union => { return encode_union(schema.fields, n, out, depth); },
            Tagged => { return encode_tagged(schema.key, schema.fields, n, out, depth, part); },
            Names => {
                let text, ok = json::as_string(n);
                for name in schema.names {
                    if ok && name == text { json::format_string(out, text); return true; }
                }
                return false;
            },
        }
    }
    scalar(tag, n, out)
}

recursive fn encode_list(tag: Tag, n: json::WireNode?, out: u8[>..]&, depth: i64) -> bool {
    if !rpc::array(n) { return false; }
    out.push('[');
    var item .= rpc::first(n);
    while item {
        if !encode(tag, false, item, out, depth+1) { return false; }
        item .= item.next;
        if item != null { out.push(','); }
    }
    out.push(']');
    true
}

// Serde's untagged enums try their variants in declaration order.
recursive fn encode_union(variants: const Field[:], n: json::WireNode?, out: u8[>..]&, depth: i64) -> bool {
    let start = out.len;
    for variant in variants {
        if encode(variant.tag, variant.many, n, out, depth) { return true; }
        out.pop_n(out.len-start);
    }
    false
}

// An internally tagged enum may also arrive as a sequence with
// its discriminant before the variant's positional fields.
recursive fn encode_tagged(key: const u8[:], variants: const Field[:], n: json::WireNode?, out: u8[>..]&, depth: i64,
                           part: Part) -> bool {
    let seq = rpc::array(n);
    let id .= if seq { rpc::nth(n, part.offset) } else { json::member(n, key) };
    let label, named = json::as_string(id);
    let index, numeric = json::as_i64(id);
    if !named && (!numeric || (!part.flatten && depth == 0)) { return false; }
    // LSIF's Entry, Element and Vertex/Edge fields share one object.
    // Each inner tagged record contributes its own discriminant.
    for variant, i in variants {
        if (named && label != variant.key) || (!named && index != i) { continue; }
        out.push(if part.flatten { ',' } else { '{' });
        json::format_key(out, key);
        json::format_string(out, variant.key);
        if !encode(variant.tag, false, n, out, depth, Part { true, if seq { part.offset+1 } else { 0 } }) { return false; }
        if !part.flatten { out.push('}'); }
        return true;
    }
    false
}

recursive fn encode_record(fields: const Field[:], sequence: bool, n: json::WireNode?, out: u8[>..]&, depth: i64,
                           part: Part) -> bool {
    if !sequence && !rpc::object(n) { return false; }
    var next .= rpc::nth(n, part.offset);
    var comma = part.flatten;
    if !part.flatten { out.push('{'); }
    for field in fields {
        if field.presence == Presence.Flatten {
            if !encode(field.tag, false, n, out, depth, Part { true, 0 }) { return false; }
            comma = true;
            continue;
        }
        let defaulted = field.presence == Presence.SkipEmpty || field.presence == Presence.DefaultFalse ||
                        field.presence == Presence.SkipFalse;
        if sequence && next == null && !defaulted { return false; }
        let child .= if sequence { next } else { json::member(n, field.key) };
        if sequence && next != null { next .= next.next; }
        let missing = !rpc::nonnull(child);
        if missing && field.presence == Presence.Skip { continue; }
        if field.presence == Presence.SkipEmpty &&
           (child == null || (rpc::array(child) && rpc::first(child) == null)) { continue; }
        if field.presence == Presence.SkipFalse {
            let b, ok = json::as_bool(child);
            if child == null || (ok && !b) { continue; }
        }
        if comma { out.push(','); }
        json::format_key(out, field.key);
        if missing && field.presence == Presence.Nullable { out.append("null"); }
        else if child == null && field.presence == Presence.DefaultFalse { out.append("false"); }
        else if !encode(field.tag, field.many, child, out, depth+1) { return false; }
        comma = true;
    }
    if sequence && next != null { return false; }
    if !part.flatten { out.push('}'); }
    true
}

fn transcode(tag: Tag, n: json::WireNode?, out: u8[>..]&) -> bool {
    let at = out.len;
    if encode(tag, false, n, out, 0) { return true; }
    out.pop_n(out.len-at);
    false
}
