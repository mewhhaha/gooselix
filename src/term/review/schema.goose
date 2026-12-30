// helix-term/src/review/store.rs deserializes a Version first and then
// the matching sidecar. Validate before importing anything into the store.
// Unknown fields are ignored. Duplicate known fields are always an error.
namespace review_schema;

import lsp.jsonrpc;
import view.encoding;
import core.chars;
import core.unicode_tables;

// json::parse represents numbers above i64::MAX as approximate floating
// point values. Sidecar IDs, dates and offsets must instead round-trip as
// u64. Recover those digits before reading fields or sorting the CLI JSON.
// The original token sign is checked separately when validating input.
fn retain_unsigned(input: const u8[:], nodes: json::Node[:]) {
    var reader = json::reader(input);
    var index = 0;
    for i in nodes.len {
        match nodes[i].val { Num => {}, _ => { continue; } }
        // Parsed nodes are in preorder. Keys and delimiters take no slot.
        while index <= i {
            let c = json::peek(reader);
            if c == 0 { return; }
            if c == '}' || c == ']' || c == ',' { reader.pos++; continue; }
            let start = reader.pos;
            if c == '{' || c == '[' { reader.pos++; }
            else {
                json::skip(reader);
                if c == '"' && json::peek(reader) == ':' { reader.pos++; continue; }
            }
            if index == i {
                let n, ok = parse_uint(input[start..reader.pos]);
                if ok { nodes[i].val = json::Value.Int { v: n as! i64 }; }
            }
            index++;
        }
    }
}

fn float_value(err: u8[>..]&, value: f64) {
    var digits: u8[>..] = [];
    json::format_number(digits, value);
    let at = find(digits, "e");
    if at > 0 && digits[at + 1] != '-' {
        format(err, digits[..at + 1], "+", digits[at + 1..]);
    } else { err.append(digits); }
}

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

// Serde quotes unexpected string values using Rust's Debug escaping,
// including non-printing characters and combining marks.
fn debug_string(out: u8[>..]&, value: const u8[:]) {
    out.push('"');
    var p = 0;
    while p < value.len {
        let c, next = hx::decode_char(value, p);
        if c == '\n' { out.append("\\n"); }
        else if c == '\r' { out.append("\\r"); }
        else if c == '\t' { out.append("\\t"); }
        else if c == 0 { out.append("\\0"); }
        else if c == '"' || c == '\\' { out.push('\\'); out.push(c as u8); }
        else if c >= ' ' && c < 127 { out.push(c as u8); }
        else {
            let category = hx::char_category_id(c);
            let extending = (hx::unicode_attrs(c) & 15) == ucd::GCB_EXTEND && !(c >= 0x1f3fb && c <= 0x1f3ff);
            if category == 0 || category >= 23 || extending {
                out.append("\\u{");
                format_uint(out, c as u64, 16);
                out.push('}');
            } else { out.append(value[p..next]); }
        }
        p = next;
    }
    out.push('"');
}

fn unexpected(node: json::Node?, expected: const u8[:], negative: bool, err: u8[>..]&) {
    guard node else { return; }
    let numeric = expected == "u32" || expected == "u64" || expected == "usize";
    let n, integer = json::as_i64(node);
    let neg_zero = negative && integer && n == 0;
    err.append(if numeric && integer && !neg_zero { "invalid value: " } else { "invalid type: " });
    match node.val {
        Null => { err.append("null"); },
        Bool b => { format(err, "boolean \x60", if b.v { "true" } else { "false" }, "\x60"); },
        Int value => {
            if neg_zero { err.append("floating point \x60-0.0\x60"); }
            else if negative { format(err, "integer \x60", value.v, "\x60"); }
            else { format(err, "integer \x60", value.v as! u64, "\x60"); }
        },
        Num n => { err.append("floating point \x60"); float_value(err, n.v); err.push(96); },
        Str s => { err.append("string "); debug_string(err, s.s); },
        Arr => { err.append("sequence"); },
        Obj => { err.append("map"); },
    }
    err.append(", expected ");
    if numeric { err.append(expected); }
    else if expected == "str" { err.append("a string"); }
    else if expected == "bool" { err.append("a boolean"); }
    else if expected == "unit" { err.append("unit"); }
    else if expected[0] == '[' { err.append("a sequence"); }
    else { format(err, "struct ", expected); }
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
    while pos < end {
        if reader.text[pos] != '\\' { pos++; continue; }
        pos += 2;
        if reader.text[pos - 1] != 'u' { continue; }
        let cp, _ = parse_uint(reader.text[pos..pos + 4], 16);
        pos += 4;
        if cp < 0xd800 || cp > 0xdfff { continue; }
        if cp < 0xdc00 {
            if pos >= end || reader.text[pos] != '\\' || reader.text[pos + 1] != 'u' {
                reader.pos = pos + (if reader.text[pos] == '\\' { 2 } else { 1 });
                err.append("unexpected end of hex escape");
                return false;
            }
            let low, _ = parse_uint(reader.text[pos + 2..pos + 6], 16);
            pos += 6;
            if low >= 0xdc00 && low <= 0xdfff { continue; }
        }
        reader.pos = pos;
        err.append("lone leading surrogate in hex escape");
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
recursive fn check(reader: json::Reader&, node: json::Node?, spec: const u8[:], err: u8[>..]&) -> bool {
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
        node.val = json::Value.Obj { count: count };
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
        node.val = json::Value.Str { s: child.key };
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
        let n, ok = json::as_i64(node);
        if ok && token != '-' && (kind != "u32" || (n as! u64) <= 4294967295) { return true; }
    }
    unexpected(node, kind, token == '-', err);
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

// The standard parser reports either the beginning or end of a bad
// string. Recover the exact offending byte for sidecar diagnostics.
fn string_error(input: const u8[:], err: u8[>..]&) -> i64 {
    var p = 0;
    while p < input.len {
        let start = p;
        p++;
        if input[start] != '"' { continue; }
        while p < input.len {
            let c = input[p];
            p++;
            if c == '"' { break; }
            if c < 32 {
                err.append("control character (\\u0000-\\u001F) found while parsing a string");
                return if start == 0 { p } else { p - 1 };
            }
            if c != '\\' { continue; }
            if p >= input.len { break; }
            let esc = input[p];
            p++;
            if esc == '"' || esc == '\\' || esc == '/' || esc == 'b' || esc == 'f' ||
                esc == 'n' || esc == 'r' || esc == 't' { continue; }
            if esc == 'u' {
                if p + 4 > input.len { break; }
                let _, valid = parse_uint(input[p..p + 4], 16);
                p += 4;
                if valid && input[p - 4] != '+' { continue; }
            }
            err.append("invalid escape");
            return p;
        }
    }
    err.append("EOF while parsing a string");
    input.len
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
    if why == "bad string" { end = string_error(input, err); }
    else if why == "trailing input" { err.append("trailing characters"); }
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
