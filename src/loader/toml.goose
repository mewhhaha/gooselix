// Streaming reader for the TOML constructs used by Helix config files.
// Values stay in the input until an option needs them. Header events also
// distinguish consecutive [[language]] records with identical section names.
namespace toml;
import std;
import core.chars;

struct Reader {
    section: u8[..512] = "",
    key: u8[..512] = "",
    header: bool = false,
    list: bool = false,
    pos: i64 = 0,
    // Preserve quoted path components for consumers building a tree.
    key_start: i64 = 0,
    key_end: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    error: bool = false,
}

// Invalid controls and malformed Unicode are errors even in comments.
// Check the whole input once before handing out any borrowed values.
fn invalid_byte(text: const u8[:]) -> i64 {
    var p = 0;
    while p < text.len {
        let c = text[p];
        if c >= 128 {
            let _, end = hx::decode_char(text, p);
            if end <= p+1 { return p; }
            p = end;
            continue;
        }
        if c == 127 { return p; }
        if c < 32 && c != '\n' && c != '\t' {
            if c != '\r' || p+1 == text.len || text[p+1] != '\n' { return p; }
        }
        p += 1;
    }
    -1
}

fn skip(s: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < s.len {
        if is_space(s[p]) { p += 1; }
        else if s[p] == '#' { while p < s.len && s[p] != '\n' { p += 1; } }
        else { break; }
    }
    return p;
}

// TOML 1.1 uses signed 64-bit integers. Signs and leading zeros are
// decimal-only syntax rules. Separators must be between two digits.
fn integer(raw: const u8[:]) -> i64, bool {
    if raw.len == 0 { return 0, false; }
    var base = 10;
    if starts_with(raw, "0x") { base = 16; }
    else if starts_with(raw, "0o") { base = 8; }
    else if starts_with(raw, "0b") { base = 2; }
    let signed = raw[0] == '-' || raw[0] == '+';
    let first = if base != 10 { 2 } else if signed { 1 } else { 0 };
    if first >= raw.len || (base == 10 && raw[first] == '0' && first+1 != raw.len) { return 0, false; }
    if parse_digit(raw[first], base) < 0 { return 0, false; }
    let digits = if base == 10 { raw } else { raw[first..] };
    if !contains(digits, '_') { return parse_int(digits, base); }
    var normalized: u8[>..] = [];
    for ch, i in digits {
        if ch != '_' { normalized.push(ch); }
        else if i+1 == digits.len || parse_digit(digits[i+1], base) < 0 { return 0, false; }
    }
    parse_int(normalized, base)
}

fn string_end(s: const u8[:], at: i64) -> i64 {
    let quote = s[at];
    let triple = at+2 < s.len && s[at+1] == quote && s[at+2] == quote;
    var p = at+(if triple { 3 } else { 1 });
    while p < s.len {
        let c = s[p];
        if c == '\\' && quote == '"' { p += 2; continue; }
        if c == quote {
            if !triple { return p+1; }
            // One or two quotes immediately before the closing
            // delimiter are part of the multiline string.
            if p+2 < s.len && s[p+1] == quote && s[p+2] == quote {
                var end = p+3;
                while end < s.len && end < p+5 && s[end] == quote { end += 1; }
                return end;
            }
        }
        if c == 127 { return -1; }
        if c < 32 && c != '\t' {
            if !triple { return -1; }
            if c != '\n' && !(c == '\r' && p+1 < s.len && s[p+1] == '\n') { return -1; }
        }
        p += 1;
    }
    return -1;
}

fn decode(raw: const u8[:], out: u8[>..]&) -> bool {
    let s = trim(raw);
    if s.len == 0 { return false; }
    if s[0] != '"' && s[0] != '\'' { out.append(s); return true; }
    if string_end(s, 0) != s.len { return false; }
    let size = if s.len >= 6 && s[1] == s[0] && s[2] == s[0] { 3 } else { 1 };
    let end = s.len-size;
    var p = size;
    if size == 3 && p < end {
        if s[p] == '\n' { p += 1; }
        else if p+1 < end && s[p] == '\r' && s[p+1] == '\n' { p += 2; }
    }
    while p < end {
        let c = s[p];
        p += 1;
        if s[0] == '\'' || c != '\\' { out.push(c); continue; }
        if p >= end { return false; }
        let esc = s[p];
        p += 1;
        if esc == 'n' { out.push('\n'); }
        else if esc == 't' { out.push('\t'); }
        else if esc == 'r' { out.push('\r'); }
        else if esc == 'b' { out.push(8); }
        else if esc == 'f' { out.push(12); }
        else if esc == 'e' { out.push(27); }
        else if esc == '\\' || esc == '"' { out.push(esc); }
        else if esc == 'u' || esc == 'U' || esc == 'x' {
            let n = if esc == 'u' { 4 } else if esc == 'x' { 2 } else { 8 };
            if p+n > end || parse_digit(s[p], 16) < 0 { return false; }
            let ch, ok = parse_int(s[p..p+n], 16);
            if !ok || ch < 0 || ch > 0x10ffff || (ch >= 0xd800 && ch <= 0xdfff) { return false; }
            push_utf8(out, ch);
            p += n;
        } else if size == 3 && is_space(esc) {
            // A line-ending backslash can have horizontal whitespace
            // before the newline. Horizontal whitespace alone is invalid.
            p -= 1;
            var continued = false;
            while p < end {
                if s[p] == '\n' { continued = true; }
                else if s[p] == '\r' {
                    if p+1 >= end || s[p+1] != '\n' { return false; }
                } else if s[p] != ' ' && s[p] != '\t' { break; }
                p += 1;
            }
            if !continued { return false; }
        } else { return false; }
    }
    return true;
}

fn key_end(text: const u8[:], at: i64, delimiter: u8) -> i64 {
    var p = at;
    while p < text.len {
        let c = text[p];
        if c == delimiter { return p; }
        if c == '\n' || c == '#' { return -1; }
        if c == '"' || c == '\'' {
            p = string_end(text, p);
            if p < 0 { return -1; }
        } else { p += 1; }
    }
    return -1;
}

fn decode_key(raw: const u8[:], out: u8[>..]&) -> bool {
    let key = trim(raw);
    if key.len == 0 { return false; }
    if key[0] == '"' || key[0] == '\'' {
        if key.len >= 3 && key[1] == key[0] && key[2] == key[0] { return false; }
        return decode(key, out);
    }
    for ch in key { if ch != '-' && ch != '_' && !ascii::is_alnum(ch) { return false; } }
    out.append(key);
    true
}

fn dotted(raw: const u8[:], out: u8[..512]&) -> bool {
    var part: u8[>..] = [];
    var p = 0;
    while p < raw.len {
        var end = key_end(raw, p, '.');
        if end == -1 { end = raw.len; }
        part.clear();
        if end+1 == raw.len || !decode_key(raw[p..end], part) || part.len+out.len+1 > out.cap { return false; }
        if out.len > 0 { out.push('.'); }
        out.append(part);
        p = end+1;
    }
    return out.len > 0;
}

// Scan until a comment, newline or top-level separator. Delimiters inside
// quoted keys, arrays or nested inline tables do not terminate a value.
fn value_end(s: const u8[:], at: i64, inline_value: bool) -> i64 {
    var p = at;
    var depth = 0;
    while p < s.len {
        let c = s[p];
        if c == '"' || c == '\'' {
            p = string_end(s, p);
            if p < 0 { return -1; }
            continue;
        }
        if depth == 0 && (c == '\n' || c == '#' || (inline_value && c == ',')) { break; }
        if c == '#' { while p < s.len && s[p] != '\n' { p += 1; } continue; }
        if c == '[' || c == '{' { depth += 1; }
        if c == ']' || c == '}' {
            depth -= 1;
            if depth < 0 { return -1; }
        }
        p += 1;
    }
    if depth != 0 { return -1; }
    while p > at && is_space(s[p-1]) { p -= 1; }
    return p;
}

// Full tree readers resolve and validate key components themselves,
// including empty quoted keys. Streaming clients use the flattened path.
fn next(text: const u8[:], r: Reader&, flatten: bool = true) -> bool {
    if r.error { return false; }
    if r.pos == 0 {
        let bad = invalid_byte(text);
        if bad >= 0 { r.pos = bad; r.error = true; return false; }
        if starts_with(text, "\xef\xbb\xbf") { r.pos = 3; }
    }
    r.pos = skip(text, r.pos);
    if r.pos >= text.len { return false; }
    r.error = true;
    r.key.clear();
    r.header = text[r.pos] == '[';
    if r.header {
        r.list = r.pos+1 < text.len && text[r.pos+1] == '[';
        let width = if r.list { 2 } else { 1 };
        let end = key_end(text, r.pos+width, ']');
        if end < 0 || (r.list && (end+1 >= text.len || text[end+1] != ']')) { return false; }
        r.section.clear();
        r.key_start = r.pos+width;
        r.key_end = end;
        if flatten && !dotted(text[r.key_start..r.key_end], r.section) { return false; }
        r.pos = end+width;
        while r.pos < text.len && (text[r.pos] == ' ' || text[r.pos] == '\t') { r.pos += 1; }
        if r.pos < text.len && text[r.pos] != '#' && text[r.pos] != '\n' && text[r.pos] != '\r' { return false; }
        r.start = r.pos;
        r.end = r.pos;
    } else {
        let eq = key_end(text, r.pos, '=');
        r.key_start = r.pos;
        r.key_end = eq;
        if eq < 0 || (flatten && !dotted(text[r.key_start..r.key_end], r.key)) { return false; }
        r.start = eq+1;
        while r.start < text.len && (text[r.start] == ' ' || text[r.start] == '\t') { r.start += 1; }
        r.end = value_end(text, r.start, false);
        if r.end <= r.start { return false; }
        r.pos = r.end;
    }
    r.error = false;
    return true;
}

fn advance(s: const u8[:], end: i64) -> i64 {
    var p = skip(s, end);
    if p == s.len { return p; }
    if s[p] != ',' { return -1; }
    return skip(s, p+1);
}

// Returns raw members, which can themselves be tables.
fn elements(raw: const u8[:]) -> const u8[:][>..] {
    var parts: const u8[:][>..] = [];
    if raw.len < 2 { return parts; }
    let s = raw[1..raw.len-1];
    var p = skip(s, 0);
    while p >= 0 && p < s.len {
        let end = value_end(s, p, true);
        if end <= p { break; }
        parts.push(s[p..end]);
        p = advance(s, end);
    }
    return parts;
}

fn array(raw: const u8[:], out: u8[>..]&, sep: u8) -> bool {
    let s = trim(raw);
    if s.len < 2 || s[0] != '[' || s[s.len-1] != ']' { return false; }
    for value, i in elements(s) {
        if i > 0 { out.push(sep); }
        if !decode(value, out) { return false; }
    }
    return true;
}

fn field(raw: const u8[:], key: const u8[:]) -> const u8[:] {
    let s = trim(raw);
    if s.len < 2 || s[0] != '{' || s[s.len-1] != '}' { return ""; }
    var name: u8[>..] = [];
    for kv in elements(s) {
        let eq = key_end(kv, 0, '=');
        name.clear();
        if eq >= 0 && decode(kv[..eq], name) && name == key { return trim(kv[eq+1..]); }
    }
    return "";
}
