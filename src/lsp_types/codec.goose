// Read and re-encode LSP records using the field and enum definitions from
// helix-lsp-types. Inputs are borrowed. An unsuccessful conversion leaves
// the caller's output buffer unchanged.
namespace protocol;
import lsp.jsonrpc;
import lsp_types.schema.registry;

fn scalar(tag: Tag, n: json::Node?, out: u8[>..]&) -> bool {
    if tag == Tag.Text {
        let text,ok = json::as_string(n);
        if !ok { return false; }
        json::format_string(out,text);
    } else if tag == Tag.Boolean {
        let b,ok = json::as_bool(n);
        if !ok { return false; }
        json::format_bool(out,b);
    } else if tag == Tag.Signed || tag == Tag.Unsigned {
        let v,ok = json::as_i64(n);
        if !ok { return false; }
        if tag == Tag.Signed && (v < -2147483648 || v > 2147483647) { return false; }
        if tag == Tag.Unsigned && (v < 0 || v > 4294967295) { return false; }
        format(out,v);
    } else if tag == Tag.Json { rpc::value(out,n); }
    else { return false; }
    true
}

recursive fn encode(tag: Tag, many: bool, n: json::Node?, out: u8[>..]&, depth: i64) -> bool {
    if n == null || depth >= 128 { return false; }
    if many {
        if !rpc::array(n) { return false; }
        out.push('[');
        var item .= rpc::first(n);
        while item {
            if !encode(tag,false,item,out,depth+1) { return false; }
            item .= item.next;
            if item != null { out.push(','); }
        }
        out.push(']');
        return true;
    }
    let schema = definition(tag);
    if schema.form == Form.Scalar { return scalar(tag,n,out); }
    if schema.form == Form.Names {
        let text,ok = json::as_string(n);
        if !ok { return false; }
        for name in schema.names {
            if name == text { json::format_string(out,text); return true; }
        }
        return false;
    }
    if schema.form == Form.Union {
        // Serde's untagged enums try their variants in declaration order.
        let start = out.len;
        for variant in schema.fields {
            if encode(variant.tag,variant.many,n,out,depth) { return true; }
            out.pop_n(out.len-start);
        }
        return false;
    }
    let sequence = rpc::array(n) && !schema.object_only;
    if !sequence && !rpc::object(n) { return false; }
    var next .= rpc::first(n);
    var comma = false;
    out.push('{');
    for field in schema.fields {
        if sequence && next == null { return false; }
        let child .= if sequence { next } else { json::member(n,field.key) };
        if sequence && next != null { next .= next.next; }
        let missing = !rpc::nonnull(child);
        if missing && field.presence == Presence.Skip { continue; }
        if comma { out.push(','); }
        json::format_key(out,field.key);
        if missing && field.presence == Presence.Nullable { out.append("null"); }
        else if !encode(field.tag,field.many,child,out,depth+1) { return false; }
        comma = true;
    }
    if sequence && next != null { return false; }
    out.push('}');
    true
}

fn transcode(tag: Tag, n: json::Node?, out: u8[>..]&) -> bool {
    let at = out.len;
    if encode(tag,false,n,out,0) { return true; }
    out.pop_n(out.len-at);
    false
}
