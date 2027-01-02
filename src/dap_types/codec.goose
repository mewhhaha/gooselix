// helix-dap-types/src/lib.rs. Decode using the declared record order and
// serde names. The transport owns the wire nodes until dispatch returns.
namespace dap_wire;

import dap_types.records;
import lsp.jsonrpc;

fn scalar(tag: Tag, n: json::WireNode?) -> bool {
    if tag == Tag.Json { return n != null; }
    if tag == Tag.Unit { return !rpc::nonnull(n); }
    if tag == Tag.Text || tag == Tag.Path { let _, ok = json::as_string(n); return ok; }
    if tag == Tag.Boolean { let _, ok = json::as_bool(n); return ok; }
    if tag == Tag.Unsigned || tag == Tag.Unsigned64 || tag == Tag.Unsigned32 || tag == Tag.Byte {
        let v, ok = json::as_u64(n);
        if !ok { return false; }
        if tag == Tag.Byte { return v <= 255; }
        if tag == Tag.Unsigned32 { return v <= 0xFFFFFFFF; }
        return true;
    }
    if tag == Tag.ThreadId || tag == Tag.Signed32 || tag == Tag.ModuleId {
        let v, ok = json::as_i64(n);
        if tag == Tag.Signed32 { return ok && v >= -2147483648 && v <= 2147483647; }
        if tag == Tag.ModuleId && !ok { let _, text = json::as_string(n); return text; }
        return ok;
    }
    if tag == Tag.ConnectionType {
        let name = rpc::text(n);
        return name == "launch" || name == "attach";
    }
    if tag == Tag.Environment {
        if !rpc::object(n) { return false; }
        var entry .= rpc::first(n);
        while entry {
            if !rpc::string_field(entry) { return false; }
            entry .= entry.next;
        }
        return true;
    }
    false
}

// A successful read gives callers one representation for map and sequence
// records. No extra tree or serialized copy is needed in the editor.
// Discard the message on failure, since nested arrays may have converted.
recursive fn decode(tag: Tag, n: json::WireNode?, optional: bool = false,
                    many: bool = false, depth: i64 = 0) -> bool {
    if optional && !rpc::nonnull(n) { return true; }
    if depth >= 128 { return false; }
    if many {
        if !rpc::array(n) { return false; }
        var item .= rpc::first(n);
        while item {
            if !decode(tag, item, false, false, depth+1) { return false; }
            item .= item.next;
        }
        return true;
    }
    let spec, record = fields(tag);
    if !record {
        return scalar(tag, n);
    }
    guard n else { return false; }
    let positional = rpc::array(n);
    if !positional && !rpc::object(n) { return false; }
    var child .= rpc::first(n);
    for f in spec {
        let value .= if positional { child } else { json::member(n, f.key) };
        if positional {
            guard child else { return false; }
            child.key = f.key;
            child .= child.next;
        }
        if !decode(f.tag, value, f.presence != Presence.Required, f.many, depth+1) { return false; }
    }
    if positional {
        if child { return false; }
        n.val = json::WireValue.Obj { count: spec.len };
    }
    true
}

// Serialize a decoded record with the fork's optional-field policy.
// Opaque JSON, including source adapter data, passes through unchanged.
recursive fn encode(tag: Tag, n: json::WireNode?, out: u8[>..]&, many: bool = false) {
    if many {
        out.push('[');
        var item .= rpc::first(n);
        while item {
            encode(tag, item, out);
            item .= item.next;
            if item { out.push(','); }
        }
        out.push(']');
        return;
    }
    if tag == Tag.ModuleId {
        let value, numeric = json::as_i64(n);
        if numeric { format(out, "\"", value, "\""); return; }
    }
    let spec, record = fields(tag);
    if !record {
        rpc::value(out, n);
        return;
    }
    out.push('{');
    var comma = false;
    for f in spec {
        let value .= json::member(n, f.key);
        if f.presence == Presence.Optional && !rpc::nonnull(value) { continue; }
        if comma { out.push(','); }
        comma = true;
        json::format_string(out, f.key);
        out.push(':');
        if rpc::nonnull(value) { encode(f.tag, value, out, f.many); }
        else { out.append("null"); }
    }
    out.push('}');
}
