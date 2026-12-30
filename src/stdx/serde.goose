// Messages for rejected values in Helix's serde data types. The caller
// supplies the expected type as it appears in the source deserializer.
namespace serde;
import stdx.json_tree;
import core.chars;
import core.unicode_tables;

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

fn unexpected(node: json::WireNode?, expected: const u8[:], err: u8[>..]&, value: bool = false) {
    guard node else { return; }
    err.append(if value { "invalid value: " } else { "invalid type: " });
    match node.val {
        Null => { err.append("null"); },
        Bool b => { format(err, "boolean \x60", if b.v { "true" } else { "false" }, "\x60"); },
        Int value => { format(err, "integer \x60", value.v, "\x60"); },
        UInt value => { err.append("integer \x60"); format_uint(err, value.v); err.push(96); },
        Num n => { err.append("floating point \x60"); float_value(err, n.v); err.push(96); },
        Str s => { err.append("string "); debug_string(err, s.s); },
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

fn syntax_error(input: const u8[:], error: const u8[:], err: u8[>..]&) {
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
    else if why == "bad string" { end = string_error(input, err); }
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
        let invalid = bad_number(input,at);
        end = min(invalid+1,input.len);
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
