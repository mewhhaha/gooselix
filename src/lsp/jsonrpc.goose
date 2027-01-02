// helix-lsp/src/jsonrpc.rs. Envelope fields are borrowed from the document
// and copied only for values that outlive a dispatch.
namespace rpc;

import std;
import stdx.json_tree;
import stdx.serde;
import lsp.json_string;

let PARSE_ERROR = -32700;
let INVALID_REQUEST = -32600;
let METHOD_NOT_FOUND = -32601;
let INVALID_PARAMS = -32602;
let INTERNAL_ERROR = -32603;

fn text(n: json::WireNode?) -> const u8[:] {
    let v, _ = json::as_string(n);
    return v;
}

fn string(n: json::WireNode?, key: const u8[:]) -> const u8[:] { text(json::member(n, key)) }

fn number(n: json::WireNode?, fallback: i64 = 0) -> i64 {
    let v, ok = json::as_i64(n);
    if ok { return v; }
    // Some JavaScript servers serialize an integer request ID as 4.0.
    let f, numeric = json::as_f64(n);
    if numeric && f >= 0.0 && f < 9007199254740992.0 {
        let i = f as i64;
        if i == f { return i; }
    }
    fallback
}

fn integer(n: json::WireNode?, key: const u8[:], fallback: i64 = 0) -> i64 {
    number(json::member(n, key), fallback)
}

fn boolean(n: json::WireNode?, key: const u8[:], fallback: bool = false) -> bool {
    let v, ok = json::as_bool(json::member(n, key));
    if ok { v } else { fallback }
}

fn first(n: json::WireNode?) -> json::WireNode? {
    guard n else { return null; }
    return n.first;
}

fn nth(n: json::WireNode?, i: i64) -> json::WireNode? {
    var p .= first(n);
    var index = 0;
    while p {
        if i == index { return p; }
        p .= p.next;
        index++;
    }
    return null;
}

// Serde record inputs can be objects or exact-length arrays in
// declaration order. Lookups borrow fields from the incoming message.
fn layout(body: json::WireNode?, count: i64) -> bool {
    if object(body) { return true; }
    array(body) && nth(body, count-1) != null && nth(body, count) == null
}

fn field(body: json::WireNode?, name: const u8[:], pos: i64) -> json::WireNode? {
    if array(body) { return nth(body, pos); }
    json::member(body, name)
}

fn string_field(n: json::WireNode?, required: bool = false) -> bool {
    let _, ok = json::as_string(n);
    ok || (!required && !nonnull(n))
}

fn unsigned_field(n: json::WireNode?) -> bool {
    let _, ok = json::as_u64(n);
    ok || !nonnull(n)
}

fn bool_field(n: json::WireNode?) -> bool {
    let _, ok = json::as_bool(n);
    ok || !nonnull(n)
}

fn nonnull(n: json::WireNode?) -> bool {
    guard n else { return false; }
    n.val != json::WireValue.Null
}

fn enabled(n: json::WireNode?, key: const u8[:]) -> bool {
    let item .= json::member(n, key);
    if !nonnull(item) { return false; }
    let b, present = json::as_bool(item);
    !present || b
}

fn array(n: json::WireNode?) -> bool {
    guard n else { return false; }
    match n.val { Arr => true, _ => false, }
}

fn object(n: json::WireNode?) -> bool {
    guard n else { return false; }
    match n.val { Obj => true, _ => false, }
}

// Retain arbitrary server-specific "data" when resolving a completion, action
// or diagnostic. An explicit stack avoids recursion on nested JSON values.
fn value(out: u8[>..]&, n: json::WireNode?) {
    let _ = map_strings(out, n) { text =>
        write_string(out, text);
        true
    };
}

// Both :toggle and :lsp-workspace-command parse a stream of serde_json
// values. Keep the start of the full input for line and column diagnostics.
fn stream_value(input: const u8[:], pos: i64&, out: u8[>..]&, err: u8[>..]&,
                prefix: const u8[:]) -> bool {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, error = json::parse_wire(input, nodes, strings, pos, true, true);
    if error.len > 0 {
        err.append(prefix);
        serde::syntax_error(input, error, err, true);
        return false;
    }
    json::order_objects(nodes);
    value(out, root);
    return true;
}

// DAP template substitution rewrites string values, leaving keys alone.
// Stop at the first failed rewrite, without traversing the remaining tree.
fn map_strings<F>(out: u8[>..]&, n: json::WireNode?) -> bool {
    guard n else { out.append("null"); return true; }
    var parents: json::WireNode?[>..<] = [];
    var cur: json::WireNode? = n;
    while cur {
        match cur.val {
            Null => { out.append("null"); },
            Int i => { format(out, i.v); },
            UInt i => { format_uint(out, i.v); },
            Num f => { serde::float_value(out, f.v); },
            Bool b => { json::format_bool(out, b.v); },
            Str t => { if !F(t.s) { return false; } },
            _ => {
                let obj = object(cur);
                out.push(if obj { '{' } else { '[' });
                let child .= cur.first;
                if child {
                    parents.push(cur);
                    if obj { json::format_key(out, child.key); }
                    cur .= child;
                    continue;
                }
                out.push(if obj { '}' } else { ']' });
            },
        }
        loop {
            if parents.len == 0 { return true; }
            let parent .= parents[parents.len - 1];
            guard cur else { return false; }
            let next .= cur.next;
            if next {
                out.push(',');
                if object(parent) { json::format_key(out, next.key); }
                cur .= next;
                break;
            }
            out.push(if object(parent) { '}' } else { ']' });
            cur .= parents.pop();
        }
    }
    true
}

enum Kind { Invalid, Request, Notification, Success, Failure }

fn classify(n: json::WireNode?) -> Kind {
    if !object(n) { return Kind.Invalid; }
    let version .= json::member(n, "jsonrpc");
    if nonnull(version) && text(version) != "2.0" { return Kind.Invalid; }
    let id .= json::member(n, "id");
    if id {
        let _, is_string = json::as_string(id);
        if id.val != json::WireValue.Null && !is_string && number(id, -1) < 0 {
            return Kind.Invalid;
        }
        if nonnull(json::member(n, "error")) { return Kind.Failure; }
        if json::member(n, "result") != null { return Kind.Success; }
    }
    if string(n, "method").len == 0 { return Kind.Invalid; }
    let params .= json::member(n, "params");
    if nonnull(params) && !object(params) && !array(params) { return Kind.Invalid; }
    if id != null { Kind.Request } else { Kind.Notification }
}

fn message(out: u8[>..]&, method: const u8[:], params: const u8[:], id: i64 = -1) {
    out.append("{\"jsonrpc\":\"2.0\",\"method\":");
    json::format_string(out, method);
    if params.len > 0 { format(out, ",\"params\":", params); }
    if id >= 0 { format(out, ",\"id\":", id); }
    out.push('}');
}

fn response(out: u8[>..]&, id: json::WireNode?, result: const u8[:], code: i64 = 0) {
    out.append("{\"jsonrpc\":\"2.0\",\"id\":");
    value(out, id);
    if code == 0 {
        format(out, ",\"result\":", if result.len == 0 { "null" } else { result });
    } else {
        format(out, ",\"error\":{\"code\":", code, ",\"message\":");
        json::format_string(out, result);
        out.push('}');
    }
    out.push('}');
}
