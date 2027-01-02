// Messages for rejected values in Helix's serde data types. The caller
// supplies the expected type as it appears in the source deserializer.
namespace serde;
import math;
import stdx.json_tree;
import stdx.debug;
import lsp.jsonrpc;

fn float_value(err: u8[>..]&, value: f64) {
    let start = err.len;
    json::format_number(err, value);
    let at = find(err[start..], "e");
    if at > 0 && err[start+at+1] != '-' {
        err.push(0);
        var p = err.len-1;
        while p > start+at+1 { err[p] = err[p-1]; p -= 1; }
        err[p] = '+';
    }
}

fn rust_float(err: u8[>..]&, value: f64) {
    if is_finite(value) { float_value(err, value); }
    else { err.append(if value != value { "NaN" } else if value < 0.0 { "-inf" } else { "inf" }); }
}

fn unexpected(node: json::WireNode?, expected: const u8[:], err: u8[>..]&, value: bool = false) {
    guard node else { return; }
    err.append(if value { "invalid value: " } else { "invalid type: " });
    match node.val {
        Null => { err.append("null"); },
        Bool b => { format(err, "boolean \x60", if b.v { "true" } else { "false" }, "\x60"); },
        Int value => { format(err, "integer \x60", value.v, "\x60"); },
        UInt value => { err.append("integer \x60"); format_uint(err, value.v); err.push(96); },
        Num n => { err.append("floating point \x60"); rust_float(err, n.v); err.push(96); },
        Str s => { err.append("string "); debug::quoted(err, s.s); },
        Arr => { err.append("sequence"); },
        Obj => { err.append("map"); },
    }
    err.append(", expected ");
    err.append(expected);
}

fn location(text: const u8[:], end: i64, err: u8[>..]&) {
    var line = 1;
    var start = 0;
    for b, i in text[..clamp(end, 0, text.len)] {
        if b == '\n' { line++; start = i + 1; }
    }
    format(err, " at line ", line, " column ", end - start);
}

fn string_error(input: const u8[:], start: i64, stream: bool, err: u8[>..]&) -> i64 {
    // The parser identifies the opening quote. Inspect this string only.
    // serde_json reads the offending byte when decoding Value. Its
    // skip-string path for ignored sidecar fields leaves the byte unread.
    var p = start+1;
    var need_low = false;
    while p < input.len {
        let c = input[p];
        p++;
        if c == '"' { break; }
        if c < 32 {
            err.append("control character (\\u0000-\\u001F) found while parsing a string");
            return if stream || start == 0 { p } else { p - 1 };
        }
        if c != '\\' { continue; }
        if p >= input.len { break; }
        let esc = input[p];
        p++;
        if esc == '"' || esc == '\\' || esc == '/' || esc == 'b' || esc == 'f' ||
           esc == 'n' || esc == 'r' || esc == 't' { continue; }
        if esc == 'u' {
            if p + 4 > input.len { break; }
            let cp, valid = parse_uint(input[p..p + 4], 16);
            p += 4;
            if valid && input[p - 4] != '+' {
                if !stream { continue; }
                let low = cp >= 0xdc00 && cp < 0xe000;
                if low != need_low {
                    err.append("lone leading surrogate in hex escape");
                    return p;
                }
                need_low = cp >= 0xd800 && cp < 0xdc00;
                if need_low {
                    if p == input.len || (input[p] == '\\' && p+1 == input.len) { break; }
                    if input[p] != '\\' || input[p+1] != 'u' {
                        err.append("unexpected end of hex escape");
                        return p + (if input[p] == '\\' { 2 } else { 1 });
                    }
                }
                continue;
            }
        }
        err.append("invalid escape");
        return p;
    }
    err.append("EOF while parsing a string");
    input.len
}

// Locate the invalid byte in a failed scan_number. No fractional or
// exponent marker can stand alone, and a leading zero ends the integer.
fn bad_number(input: const u8[:], at: i64) -> i64 {
    var p = at;
    if input[p] == '-' { p += 1; }
    if p == input.len || !ascii::is_digit(input[p]) { return p; }
    if input[p] == '0' { p += 1; }
    else { while p < input.len && ascii::is_digit(input[p]) { p += 1; } }
    if p < input.len && input[p] == '.' {
        p += 1;
        if p == input.len || !ascii::is_digit(input[p]) { return p; }
        while p < input.len && ascii::is_digit(input[p]) { p += 1; }
    }
    if p < input.len && (input[p] == 'e' || input[p] == 'E') {
        p += 1;
        if p < input.len && (input[p] == '+' || input[p] == '-') { p += 1; }
    }
    return p;
}

fn syntax_error(input: const u8[:], error: const u8[:], err: u8[>..]&, stream: bool = false) {
    let pos = find(error, " at byte ");
    if pos < 6 { err.append(error); return; }
    let at, parsed = parse_int(error[pos + 9..]);
    if !parsed || at < 0 || at > input.len { err.append(error); return; }
    let why = error[6..pos];
    var end = min(input.len, at + 1);
    let next = if at < input.len { input[at] } else { 0 };
    var previous = at;
    while previous > 0 && json::is_space(input[previous-1]) { previous -= 1; }
    let before = if previous > 0 { input[previous-1] } else { 0 };
    if why == "number out of range" || why == "recursion limit exceeded" ||
       why == "unexpected end of hex escape" || why == "lone leading surrogate in hex escape" {
        err.append(why);
    }
    else if why == "bad string" { end = string_error(input, at, stream, err); }
    else if why == "trailing input" { err.append("trailing characters"); }
    else if why == "unclosed object" || (at == input.len && why == "expected ':'") {
        err.append("EOF while parsing an object");
    } else if why == "unclosed array" { err.append("EOF while parsing a list"); }
    else if at == input.len && before == '{' { err.append("EOF while parsing an object"); }
    else if at == input.len && before == '[' { err.append("EOF while parsing a list"); }
    else if at == input.len { err.append("EOF while parsing a value"); }
    else if before == ',' && ((why == "expected a key" && next == '}') || (why == "expected a value" && next == ']')) {
        err.append("trailing comma");
    } else if why == "expected a key" { err.append("key must be a string"); }
    else if why == "expected ':'" { err.append("expected \x60:\x60"); }
    else if why == "expected ',' or '}'" { err.append("expected \x60,\x60 or \x60}\x60"); }
    else if why == "expected ',' or ']'" { err.append("expected \x60,\x60 or \x60]\x60"); }
    else if why == "bad number" {
        let invalid = bad_number(input, at);
        end = min(invalid+1, input.len);
        if invalid == input.len { err.append("EOF while parsing a value"); }
        else { err.append("invalid number"); }
    }
    else if next == 'f' || next == 't' || next == 'n' {
        let word = if next == 'f' { "false" } else if next == 't' { "true" } else { "null" };
        while end < input.len && end - at < word.len && input[end] == word[end - at] { end++; }
        if end == input.len { err.append("EOF while parsing a value"); }
        else { err.append("expected ident"); end++; }
    } else { err.append("expected value"); }
    location(input, end, err);
}

fn listed(list: const u8[:], name: const u8[:]) -> bool {
    for item in split(list, ' ') { if item == name { return true; } }
    false
}

fn unknown(kind: const u8[:], key: const u8[:], list: const u8[:], err: u8[>..]&) {
    var count = 0;
    for _ in split(list, ' ') { count += 1; }
    format(err, "unknown ", kind, " \x60", key, "\x60, expected ");
    if count > 2 { err.append("one of "); }
    var first = true;
    for variant in split(list, ' ') {
        if !first { err.append(if count == 2 { " or " } else { ", " }); }
        format(err, "\x60", variant, "\x60");
        first = false;
    }
}

fn toml_type(node: json::WireNode&) -> const u8[:] {
    match node.val { Bool => "boolean", Num => "float", Str => "string", _ => "integer", }
}

const NOT_A_VARIANT = "invalid type: unit variant, expected string only";

// serde also accepts an externally tagged unit variant, e.g. {"bar":null}.
// TOML encodes a unit as an empty table or array in the tagged form.
fn unit_variant(node: json::WireNode?, list: const u8[:], err: u8[>..]&, from_toml: bool) -> const u8[:], bool {
    let text, is_text = json::as_string(node);
    if is_text {
        if listed(list, text) { return text, true; }
        unknown("variant", text, list, err);
    } else if rpc::object(node) {
        let field .= rpc::first(node);
        if field && !field.next {
            if !listed(list, field.key) { unknown("variant", field.key, list, err); }
            else if from_toml && !rpc::array(field) && !rpc::object(field) {
                format(err, "expected table, found ", toml_type(field));
            }
            else if from_toml && (rpc::array(field) || rpc::object(field)) && !field.first { return field.key, true; }
            else if field.val != json::WireValue.Null { unexpected(field, "unit", err); }
            else { return field.key, true; }
        } else if from_toml {
            err.append(if field { "wanted exactly 1 element, more than 1 element" }
                       else { "wanted exactly 1 element, found 0 elements" });
        } else { unexpected(node, "map with a single key", err, true); }
    } else if from_toml { err.append(NOT_A_VARIANT); }
    else { unexpected(node, "string or map", err); }
    return "", false;
}
