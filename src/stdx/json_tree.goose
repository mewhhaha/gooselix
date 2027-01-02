// Document tree adapted from goose-to-wasm stdlib/json.goose at
// ad1e5a32. Copyright (c) 2026 Jacob Torrång. See LICENSE-goose.
// The standard token scanner and string codec serve both readers.
// WireNode keeps server data and review IDs exact through u64::MAX.
namespace json;
import json;

struct WireNode { next: WireNode&<u32>?, first: WireNode&<u32>?, key: const u8[:], val: WireValue }

enum WireValue {
    Null,
    Bool { v: bool },
    Int { v: i64 },
    UInt { v: u64 },
    Num { v: f64 },
    Str { s: const u8[:] },
    Arr { count: i64 },
    Obj { count: i64 },
}

// serde_json represents the full positive u64 range as integers.
// scan_number classifies values beyond i64::MAX as floats. Re-read
// only the unsigned candidates, before their token bytes are released.
// Negative zero is a float in serde_json even without a decimal point.
fn wire_number(token: const u8[:], number: Number) -> WireValue {
    if number.is_int {
        if number.int == 0 && token[0] == '-' { return WireValue.Num { v: -0.0 }; }
        return WireValue.Int { v: number.int };
    }
    if token.len >= 19 && token.len <= 20 {
        let v, ok = parse_uint(token);
        if ok { return WireValue.UInt { v: v }; }
    }
    WireValue.Num { v: number.value }
}

// Helix uses serde_json's default decimal conversion. Scale the largest
// leading integer that fits u64 by the rounded power of ten. This can
// differ from rounding the entire token once, even for short input such
// as 1.2e31. A toggle echoes that result, including in type errors.
fn stream_decimal(token: const u8[:], nearest: f64) -> f64 {
    let limit: u64 = 18446744073709551615;
    var mantissa: u64 = 0;
    var scale = 0;
    var fractional = false;
    var full = false;
    let negative = token[0] == '-';
    var p = if negative { 1 } else { 0 };
    while p < token.len {
        let c = token[p];
        p += 1;
        if c == '.' { fractional = true; continue; }
        if c == 'e' || c == 'E' {
            let exponent, _ = scan_exponent(token, p);
            scale += exponent;
            break;
        }
        let digit: u64 = c-'0';
        if full || mantissa > (limit-digit)/10 {
            full = true;
            if !fractional { scale += 1; }
        } else {
            mantissa = mantissa*10+digit;
            if fractional { scale -= 1; }
        }
    }
    if mantissa == 0 || scale > 308 || scale < -350 { return nearest; }
    var value: f64 = mantissa;
    if scale < -308 { value /= 1e308; scale += 308; }
    if scale != 0 {
        var power: u8[..8] = "1e";
        format(power, abs(scale));
        let factor = scan_number(power, 0).value;
        if scale > 0 { value *= factor; } else { value /= factor; }
    }
    return if negative { -value } else { value };
}

// A container the parser is inside of: its node, its last child so far and
// how many it has, and whether it is an object.
struct WireOpen { node: WireNode?, last: WireNode?, count: i64, is_obj: bool }

// parse's result for text that stops being JSON at byte pos. The message has
// a fixed capacity because a new T[>..] in this place would slow down the
// whole program, see docs/porting.md.
type WireError = u8[..96];
fn wire_error(what: const u8[:], pos: i64) -> WireNode?, WireError {
    var message: WireError = [];
    format(message, "json: ", what, " at byte ", pos);
    return null, message;
}

// An escaped surrogate pair decodes to one scalar. Goose also retains
// lone halves for round-tripping protocol strings, but serde_json::Value
// rejects them. Only inspect the raw escapes on this stricter path.
fn surrogate_error(text: const u8[:], start: i64, end: i64) -> const u8[:], i64 {
    var p = start;
    while p < end {
        if text[p] != '\\' { p += 1; continue; }
        p += 2;
        if text[p-1] != 'u' { continue; }
        if p+4 > end { break; }
        let cp, _ = parse_uint(text[p..p+4], 16);
        p += 4;
        if cp < 0xd800 || cp > 0xdfff { continue; }
        if cp < 0xdc00 {
            if p >= end || text[p] != '\\' || text[p+1] != 'u' {
                return "unexpected end of hex escape", p+(if p < end && text[p] == '\\' { 1 } else { 0 });
            }
            if p+6 > end { break; }
            let low, _ = parse_uint(text[p+2..p+6], 16);
            p += 6;
            if low >= 0xdc00 && low <= 0xdfff { continue; }
        }
        return "lone leading surrogate in hex escape", p-1;
    }
    return "", 0;
}

// For an enormous positive exponent serde_json stops at the first
// digit that overflows its i32 accumulator. Other range errors point
// to the end of the numeric token.
fn number_error_position(text: const u8[:], start: i64, end: i64) -> i64 {
    var p = start;
    while p < end && text[p] != 'e' && text[p] != 'E' { p += 1; }
    p += 1;
    if p < end && text[p] == '+' { p += 1; }
    if p < end && text[p] == '-' { return end-1; }
    var value = 0;
    while p < end {
        value = value * 10 + (text[p]-'0');
        if value > 2147483647 { return p; }
        p += 1;
    }
    return end-1;
}

fn stream_boundary(c: u8) -> bool {
    is_space(c) || c == '"' || c == '[' || c == ']' || c == '{' || c == '}' || c == ',' || c == ':'
}

// Parses text into doc and returns the root, or null and a message naming
// the byte where the text stops being JSON. Strings with escapes are
// decoded onto `decoded`. The parse is one loop over the values in text
// order, with the innermost container in locals and the ones around it on
// a stack. Each node is linked from its previous sibling, or its parent,
// as it is pushed.
fn parse(text: u8[:], doc: WireNode[>..]&, decoded: u8[>..]&, strict: bool = false) -> WireNode?, WireError {
    var pos = 0;
    return parse_wire(text, doc, decoded, pos, false, strict);
}

// StreamDeserializer stops after one complete value. Keep byte positions
// relative to the entire input so errors in later values point at the
// original command, including the spaces between values.
fn parse_wire(text: u8[:], doc: WireNode[>..]&, decoded: u8[>..]&, pos: i64&,
              stream: bool, strict: bool) -> WireNode?, WireError {
    var root:   WireNode? = null;
    var parent: WireNode? = null;       // the innermost container,
    var last:   WireNode? = null;       // its last child so far,
    var count = 0;                  // how many it has,
    var is_obj = false;             // and whether it is an object
    var outer: WireOpen[>..<] = [];     // the containers around it, innermost last
    var member = false;             // whether the value at the cursor has a key

    // The string whose opening quote is at pos: a slice of the text, or of
    // `decoded` when it holds escapes.
    fn string() -> const u8[:] {
        let start = pos + 1;
        let end, escaped = scan_string(text, start);
        if end >= 0 {
            pos = end + 1;
            if !escaped { return text[start..end]; }
            let s, ok = decode_string(text, start, end, decoded);
            if strict && ok && contains(s, 0xed) {
                let why, at = surrogate_error(text, start, end);
                if why.len > 0 { return wire_error(why, at) from parse_wire; }
            }
            if ok { return s; }
        }
        return wire_error("bad string", start-1) from parse_wire;
    }

    // An object member's key and its colon.
    fn member_key() -> const u8[:] {
        pos = skip_space(text, pos);
        guard pos < text.len && text[pos] == '"' else { return wire_error("expected a key", pos) from parse_wire; }
        let k = string();
        pos = skip_space(text, pos);
        guard pos < text.len && text[pos] == ':' else { return wire_error("expected ':'", pos) from parse_wire; }
        pos++;
        return k;
    }

    fn word(w: u8[:]) {
        guard pos + w.len <= text.len && text[pos..pos + w.len] == w else { return wire_error("expected a value", pos) from parse_wire; }
        pos += w.len;
    }

    // The value at pos, c its first byte; a container's count is filled in
    // when it closes.
    fn value(c: u8) -> WireValue {
        if c == '{' { return WireValue.Obj { count: 0 }; }
        if c == '[' { return WireValue.Arr { count: 0 }; }
        if c == '"' { return WireValue.Str { s: string() }; }
        if c == 't' { word("true"); return WireValue.Bool { v: true }; }
        if c == 'f' { word("false"); return WireValue.Bool { v: false }; }
        if c == 'n' { word("null"); return WireValue.Null; }
        let n = scan_number(text, pos);
        guard n.end > pos else {
            let what = if c == '-' || ascii::is_digit(c) { "bad number" } else { "expected a value" };
            return wire_error(what, pos) from parse_wire;
        }
        if strict && n.value - n.value != 0.0 {
            return wire_error("number out of range", number_error_position(text, pos, n.end)) from parse_wire;
        }
        let token = text[pos..n.end];
        pos = n.end;
        let parsed = wire_number(token, n);
        if stream {
            match parsed {
                Num f => {
                    let scaled = stream_decimal(token, f.v);
                    if scaled - scaled != 0.0 {
                        return wire_error("number out of range", n.end-1) from parse_wire;
                    }
                    return WireValue.Num { v: scaled };
                },
                _ => {},
            }
        }
        return parsed;
    }

    loop {
        let key = if member { member_key() } else { "" };
        pos = skip_space(text, pos);
        guard pos < text.len else { return wire_error("unexpected end of input", pos); }
        let c = text[pos];
        let val = value(c);
        let node .= doc.push(WireNode { next: null, first: null, key: key, val: val });
        if last { last.next .= node; } else if parent { parent.first .= node; } else { root .= node; }
        last .= node;
        count++;
        if c == '{' || c == '[' {
            if strict && outer.len >= 127 { return wire_error("recursion limit exceeded", pos); }
            outer.push(WireOpen { node: parent, last: last, count: count, is_obj: is_obj });
            parent .= node;
            last .= null;
            count = 0;
            is_obj = c == '{';
            pos = skip_space(text, pos + 1);
            if pos >= text.len || text[pos] != (if is_obj { '}' } else { ']' }) {
                member = is_obj;
                continue;
            }
        } else {
            if stream && outer.len == 0 {
                if c != '"' && pos < text.len && !stream_boundary(text[pos]) {
                    return wire_error("trailing input", pos);
                }
                return root, "";
            }
            pos = skip_space(text, pos);
        }
        // Past a value: each close bracket completes the innermost container,
        // and a comma starts the next value.
        var more = false;
        while outer.len > 0 && pos < text.len {
            let d = text[pos];
            if d == ',' { pos++; more = true; break; }
            guard d == (if is_obj { '}' } else { ']' }) else {
                return wire_error(if is_obj { "expected ',' or '}'" } else { "expected ',' or ']'" }, pos);
            }
            pos++;
            if parent { parent.val = if is_obj { WireValue.Obj { count: count } } else { WireValue.Arr { count: count } }; }
            let o = outer[outer.len - 1];
            outer.pop();
            parent .= o.node;
            last .= o.last;
            count = o.count;
            is_obj = o.is_obj;
            if stream && outer.len == 0 { return root, ""; }
            pos = skip_space(text, pos);
        }
        if more { member = is_obj; continue; }
        guard outer.len == 0 else { return wire_error(if is_obj { "unclosed object" } else { "unclosed array" }, pos); }
        guard pos == text.len else { return wire_error("trailing input", pos); }
        return root, "";
    }
}

// The first member of object n named key; null if there is none, or if n
// is no object or null itself, so that lookups chain.
fn member(n: WireNode?, key: u8[:]) -> WireNode? {
    guard n else { return null; }
    match n.val {
        Obj => {},
        _ => { return null; },
    }
    var c = n.first;
    while c {
        if c.key == key { return c; }
        c .= c.next;
    }
    return null;
}

// A number's value as an f64; false for anything else.
fn as_f64(n: WireNode?) -> f64, bool {
    guard n else { return 0.0, false; }
    match n.val {
        Num x => { return x.v, true; },
        Int i => { return i.v, true; },
        UInt i => { return i.v, true; },
        _ => { return 0.0, false; },
    }
}

// An integer's value; false for anything else, a number with a fraction or
// an exponent included.
fn as_i64(n: WireNode?) -> i64, bool {
    guard n else { return 0, false; }
    match n.val {
        Int i => { return i.v, true; },
        _ => { return 0, false; },
    }
}

fn as_u64(n: WireNode?) -> u64, bool {
    guard n else { return 0, false; }
    match n.val {
        UInt i => { return i.v, true; },
        Int i => { if i.v >= 0 { return i.v as u64, true; } },
        _ => {},
    }
    return 0, false;
}

fn as_bool(n: WireNode?) -> bool, bool {
    guard n else { return false, false; }
    match n.val {
        Bool b => { return b.v, true; },
        _ => { return false, false; },
    }
}

// A string's text, a view of the parsed text or of `decoded`; false for
// anything else.
fn as_string(n: WireNode?) -> const u8[:], bool {
    guard n else { return "", false; }
    match n.val {
        Str t => { return t.s, true; },
        _ => { return "", false; },
    }
}

// An editor option or a CLI reply goes through serde_json::Value. That
// type stores object fields in key order and replaces an earlier occurrence
// of the same key. Keep this explicit: protocol decoding and sidecar schema
// checks need the original member order, including any duplicates.
struct ObjectEntry { item: WireNode?, key: const u8[:], ordinal: i64 }

fn order_objects(doc: WireNode[:]) {
    var fields: ObjectEntry[>..<] = [];
    for &node in doc {
        let size = match node.val { Obj o => o.count, _ => 0, };
        if size < 2 { continue; }
        fields.clear();
        var cur .= node.first;
        while cur {
            fields.push(ObjectEntry { item: cur, key: cur.key, ordinal: fields.len });
            cur .= cur.next;
        }
        sort(fields) { a, b => compare(a.key, b.key) < 0 || (a.key == b.key && a.ordinal < b.ordinal) };
        var last: WireNode? = null;
        var count = 0;
        for entry, i in fields {
            if i+1 < fields.len && entry.key == fields[i+1].key { continue; }
            if last { last.next .= entry.item; } else { node.first .= entry.item; }
            last .= entry.item;
            count += 1;
        }
        if last { last.next .= null; }
        node.val = WireValue.Obj { count: count };
    }
}
