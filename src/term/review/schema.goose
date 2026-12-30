// helix-term/src/review/store.rs deserializes a Version first and then
// the matching sidecar. Validate before importing anything into the store.
// Unknown fields are ignored. Duplicate known fields are always an error.
namespace review_schema;

import lsp.jsonrpc;
import view.encoding;
import stdx.serde;

// ? means nullable, + means a missing value receives the serde default.
fn fields(kind: const u8[:]) -> const u8[:] {
    if kind == "Version" { return "version:u32"; }
    if kind == "Legacy" { return "comments:[ReviewComment]"; }
    if kind == "ReviewComment" { return "id:u64 anchor:CommentAnchor text:str"; }
    if kind == "ReviewSidecar" {
        return "version:u32 next_id:u64 active_review:?str reviews:[ReviewSession] threads:[ReviewThread]";
    }
    if kind == "ReviewSession" {
        return "id:str aliases:+[str] target:str editor_only:+bool branch:?str pr:?str snapshot:ReviewSnapshot created_at:u64 updated_at:u64";
    }
    if kind == "ReviewSnapshot" {
        return "target_commit:?str base_commit:?str head_commit:?str content_hash:str base_content_hash:?str";
    }
    if kind == "ReviewThread" {
        return "id:u64 review_id:str anchor:CommentAnchor original_anchor:CommentAnchor anchor_content_hash:?str snapshot:ReviewSnapshot resolved:bool messages:[ReviewMessage]";
    }
    if kind == "ReviewMessage" { return "id:u64 author:str created_at:u64 updated_at:u64 text:str"; }
    if kind == "CommentAnchor" {
        return "side:side reference:?str range:Range quote:str prefix:str suffix:str selection_hash:?str";
    }
    if kind == "Range" { return "start:usize end:usize"; }
    ""
}

fn unexpected(node: json::WireNode?, expected: const u8[:], err: u8[>..]&) {
    guard node else { return; }
    let numeric = expected == "u32" || expected == "u64" || expected == "usize";
    let integer = match node.val { Int => true, UInt => true, _ => false, };
    if numeric { serde::unexpected(node,expected,err,integer); return; }
    if expected == "str" { serde::unexpected(node,"a string",err); }
    else if expected == "bool" { serde::unexpected(node,"a boolean",err); }
    else if expected == "unit" { serde::unexpected(node,"unit",err); }
    else if expected[0] == '[' { serde::unexpected(node,"a sequence",err); }
    else {
        var name: u8[>..] = [];
        format(name,"struct ",expected);
        serde::unexpected(node,name,err);
    }
}

// Goose accepts lone UTF-16 halves in a JSON string. Serde rejects them
// when converting a known field or key to a Rust string. Unknown values
// are ignored as a whole without attempting that conversion.
fn check_string(reader: json::Reader&, decoded: const u8[:], err: u8[>..]&) -> bool {
    let _ = json::peek(reader);
    var pos = reader.pos + 1;
    json::skip(reader);
    if encoding::valid_utf8(decoded) { return true; }
    let end = reader.pos - 1;
    let why,at = json::surrogate_error(reader.text,pos,end);
    if why.len > 0 {
        reader.pos = at+1;
        err.append(why);
        return false;
    }
    err.append("invalid unicode code point");
    false
}

// Struct fields deserialize from named maps or positional sequences. Keep
// the canonical field names in the parsed tree for the model reader.
fn sequence_length(kind: const u8[:], actual: i64, size: i64, err: u8[>..]&) {
    format(err, "invalid length ", actual, ", expected struct ", kind);
    if kind != "Range" { format(err, " with ", size, if size == 1 { " element" } else { " elements" }); }
}

fn variant(side: const u8[:], err: u8[>..]&) -> bool {
    if side == "current" || side == "base" { return true; }
    format(err, "unknown variant \x60", side, "\x60, expected \x60current\x60 or \x60base\x60");
    false
}

// The JSON parser has already checked delimiters. Advance a parallel
// reader over the original spelling so diagnostics retain byte columns,
// including in escaped keys and multi-line sidecars.
recursive fn check(reader: json::Reader&, node: json::WireNode?, spec: const u8[:], err: u8[>..]&) -> bool {
    let optional = spec[0] == '?' || spec[0] == '+';
    let kind = if optional { spec[1..] } else { spec };
    let token = json::peek(reader);
    if spec[0] == '?' && token == 'n' { json::skip(reader); return true; }
    let shape = fields(kind);
    if shape.len > 0 && token == '[' {
        guard node else { return false; }
        reader.pos++;
        var child .= rpc::first(node);
        var count = 0;
        var size = 0;
        var offset = 0;
        while offset < shape.len {
            let at = find(shape[offset..], " ");
            let end = if at < 0 { shape.len } else { offset + at };
            let field = shape[offset..end];
            offset = end + 1;
            size++;
            if child {
                let pos = find(field, ":");
                child.key = field[..pos];
                if !check(reader, child, field[pos + 1..], err) { return false; }
                count++;
                child .= child.next;
                if child { let _ = json::peek(reader); reader.pos++; }
            }
        }
        let _ = json::peek(reader);
        reader.pos++;
        if child { err.append("trailing characters"); return false; }
        // Only selection_hash has a trailing #[serde(default)].
        if count < size && !(kind == "CommentAnchor" && count + 1 == size) {
            sequence_length(kind, count, size, err);
            return false;
        }
        node.val = json::WireValue.Obj { count: count };
        return true;
    }
    if shape.len > 0 && token == '{' {
        reader.pos++;
        var seen = 0;
        var child .= rpc::first(node);
        while child {
            if !check_string(reader, child.key, err) { return false; }
            var mask = 1;
            var expected: const u8[:] = "";
            for field in split(shape, ' ') {
                let pos = find(field, ":");
                if field[..pos] == child.key {
                    if (seen & mask) != 0 {
                        format(err, "duplicate field \x60", child.key, "\x60");
                        return false;
                    }
                    seen |= mask;
                    expected = field[pos + 1..];
                    break;
                }
                mask <<= 1;
            }
            if kind == "Range" && expected.len == 0 {
                format(err, "unknown field \x60", child.key, "\x60, expected \x60start\x60 or \x60end\x60");
                return false;
            }
            let _ = json::peek(reader);
            reader.pos++;
            if expected.len == 0 { json::skip(reader); }
            else if !check(reader, child, expected, err) { return false; }
            child .= child.next;
            if child { let _ = json::peek(reader); reader.pos++; }
        }
        let _ = json::peek(reader);
        reader.pos++;
        var bit = 1;
        for field in split(shape, ' ') {
            let at = find(field, ":");
            let flag = field[at + 1];
            if (seen & bit) == 0 && flag != '?' && flag != '+' {
                format(err, "missing field \x60", field[..at], "\x60");
                return false;
            }
            bit <<= 1;
        }
        return true;
    }
    if kind[0] == '[' && token == '[' {
        reader.pos++;
        var item .= rpc::first(node);
        while item {
            if !check(reader, item, kind[1..kind.len - 1], err) { return false; }
            item .= item.next;
            if item { let _ = json::peek(reader); reader.pos++; }
        }
        let _ = json::peek(reader);
        reader.pos++;
        return true;
    }
    if kind == "side" && token != '"' {
        guard node else { return false; }
        reader.pos++;
        if token != '{' { err.append("expected value"); return false; }
        var child .= rpc::first(node);
        guard child else {
            let _ = json::peek(reader);
            reader.pos++;
            err.append("expected value");
            return false;
        }
        if !check_string(reader, child.key, err) { return false; }
        if !variant(child.key, err) { return false; }
        let _ = json::peek(reader);
        reader.pos++;
        if !check(reader, child, "unit", err) { return false; }
        let _ = json::peek(reader);
        if child.next != null { err.append("expected value"); return false; }
        reader.pos++;
        node.val = json::WireValue.Str { s: child.key };
        return true;
    }
    if token == '"' {
        if !check_string(reader, rpc::text(node), err) { return false; }
    } else if token != '{' && token != '[' { json::skip(reader); }
    if kind == "unit" && token == 'n' { return true; }
    if kind == "str" && token == '"' { return true; }
    if kind == "bool" && (token == 't' || token == 'f') { return true; }
    if kind == "side" { return variant(rpc::text(node), err); }
    if kind == "u32" || kind == "u64" || kind == "usize" {
        let n, ok = json::as_u64(node);
        if ok && token != '-' && (kind != "u32" || n <= 4294967295) { return true; }
    }
    unexpected(node, kind, err);
    false
}

fn valid(input: const u8[:], root: json::WireNode?, kind: const u8[:], err: u8[>..]&) -> bool {
    var reader = json::reader(input);
    var message: u8[>..] = [];
    if check(reader, root, kind, message) { return true; }
    if kind != "Legacy" { err.append("Invalid review sidecar: "); }
    err.append(message);
    serde::location(input, reader.pos, err);
    false
}
