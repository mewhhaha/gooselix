// helix-term/src/review/store.rs deserializes a Version first and then
// the matching sidecar. Validate before importing anything into the store.
// Unknown fields are ignored. Duplicate known fields are always an error.
namespace review_schema;

import lsp.jsonrpc;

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

fn location(text: const u8[:], end: i64, err: u8[>..]&) {
    var line = 1;
    var start = 0;
    for b, i in text[..clamp(end, 0, text.len)] {
        if b == '\n' { line++; start = i + 1; }
    }
    format(err, " at line ", line, " column ", end - start);
}

fn unexpected(node: json::Node?, expected: const u8[:], err: u8[>..]&) {
    guard node else { return; }
    let numeric = expected == "u32" || expected == "u64" || expected == "usize";
    let _, integer = json::as_i64(node);
    err.append(if numeric && integer { "invalid value: " } else { "invalid type: " });
    match node.val {
        Null => { err.append("null"); },
        Bool b => { format(err, "boolean \x60", if b.v { "true" } else { "false" }, "\x60"); },
        Int n => { format(err, "integer \x60", n.v, "\x60"); },
        Num n => { err.append("floating point \x60"); json::format_number(err, n.v); err.push(96); },
        Str s => { err.append("string "); json::format_string(err, s.s); },
        Arr => { err.append("sequence"); },
        Obj => { err.append("map"); },
    }
    err.append(", expected ");
    if numeric { err.append(expected); }
    else if expected == "str" { err.append("a string"); }
    else if expected == "bool" { err.append("a boolean"); }
    else if expected == "side" { err.append("value"); }
    else if expected[0] == '[' { err.append("a sequence"); }
    else { format(err, "struct ", expected); }
}

// The JSON parser has already checked delimiters. Advance a parallel
// reader over the original spelling so diagnostics retain byte columns,
// including in escaped keys and multi-line sidecars.
recursive fn check(reader: json::Reader&, node: json::Node?, spec: const u8[:], err: u8[>..]&) -> bool {
    let optional = spec[0] == '?' || spec[0] == '+';
    let kind = if optional { spec[1..] } else { spec };
    let token = json::peek(reader);
    if spec[0] == '?' && token == 'n' { json::skip(reader); return true; }
    let shape = fields(kind);
    if shape.len > 0 && token == '{' {
        reader.pos++;
        var seen = 0;
        var child .= rpc::first(node);
        while child {
            json::skip(reader);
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
    if token != '{' && token != '[' { json::skip(reader); }
    if kind == "str" && token == '"' { return true; }
    if kind == "bool" && (token == 't' || token == 'f') { return true; }
    if kind == "side" && token == '"' {
        let side = rpc::text(node);
        if side == "current" || side == "base" { return true; }
        format(err, "unknown variant \x60", side, "\x60, expected \x60current\x60 or \x60base\x60");
        return false;
    }
    if kind == "u32" || kind == "u64" || kind == "usize" {
        let n, ok = json::as_i64(node);
        if ok && n >= 0 && (kind != "u32" || n <= 4294967295) { return true; }
    }
    if kind == "Version" && token == '[' && rpc::first(node) == null {
        reader.pos++;
        let _ = json::peek(reader);
        reader.pos++;
        err.append("invalid length 0, expected struct Version with 1 element");
        return false;
    }
    unexpected(node, kind, err);
    false
}

fn valid(input: const u8[:], root: json::Node?, kind: const u8[:], err: u8[>..]&) -> bool {
    var reader = json::reader(input);
    var message: u8[>..] = [];
    if check(reader, root, kind, message) { return true; }
    if kind != "Legacy" { err.append("Invalid review sidecar: "); }
    err.append(message);
    location(input, reader.pos, err);
    false
}

fn syntax_error(input: const u8[:], error: const u8[:], err: u8[>..]&) {
    err.append("Invalid review sidecar: ");
    let pos = find(error, " at byte ");
    if pos < 6 { err.append(error); return; }
    let at, parsed = parse_int(error[pos + 9..]);
    if !parsed || at < 0 || at > input.len { err.append(error); return; }
    let why = error[6..pos];
    var end = min(input.len, at + 1);
    let next = if at < input.len { input[at] } else { 0 };
    if why == "trailing input" { err.append("trailing characters"); }
    else if why == "unclosed object" || (at == input.len && why == "expected ':'") {
        err.append("EOF while parsing an object");
    } else if why == "unclosed array" { err.append("EOF while parsing a list"); }
    else if at == input.len { err.append("EOF while parsing a value"); }
    else if (why == "expected a key" && next == '}') || (why == "expected a value" && next == ']') {
        err.append("trailing comma");
    } else if why == "expected a key" { err.append("key must be a string"); }
    else if why == "expected ':'" { err.append("expected \x60:\x60"); }
    else if why == "expected ',' or '}'" { err.append("expected \x60,\x60 or \x60}\x60"); }
    else if why == "expected ',' or ']'" { err.append("expected \x60,\x60 or \x60]\x60"); }
    else if why == "bad number" { err.append("invalid number"); }
    else if next == 'f' || next == 't' || next == 'n' {
        let word = if next == 'f' { "false" } else if next == 't' { "true" } else { "null" };
        while end < input.len && end - at < word.len && input[end] == word[end - at] { end++; }
        if end == input.len { err.append("EOF while parsing a value"); }
        else { err.append("expected ident"); end++; }
    } else { err.append("expected value"); }
    location(input, end, err);
}
