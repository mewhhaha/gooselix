// helix-core/src/snippets/parser.rs. Elements are stored in preorder,
// with a past-the-end index for jumping over nested default values.
namespace snippet;

import std;

enum Kind { Text, Stop, Placeholder, Choice, Variable, Transform }

struct Element {
    kind: Kind, a: i64, b: i64,
    id: i64 = -1,
    past: i64 = 0,
    definition: i64 = -1,
    first: i64 = 0, second: i64 = 0, third: i64 = 0, last: i64 = 0,
}

fn name_start(c: u8) -> bool { c == '_' || ascii::is_alpha(c) }

fn until(source: const u8[:], at: i64, delimiter: u8) -> i64 {
    var p = at;
    while p < source.len {
        if source[p] == '\\' { p += 2; continue; }
        if source[p] == delimiter { return p; }
        p++;
    }
    -1
}

// Only a braced numeric capture's instructions can contain an unescaped
// slash in the replacement. Other braces are ordinary characters.
fn regex_delimiter(source: const u8[:], at: i64, replacement: bool) -> i64 {
    var p = at;
    while p < source.len {
        if source[p] == '/' { return p; }
        if source[p] == '\\' && p + 1 < source.len &&
           (source[p + 1] == '/' || (replacement && source[p + 1] == '\\')) {
            p += 2;
            continue;
        }
        if replacement && source[p] == '$' && p + 2 < source.len &&
           source[p + 1] == '{' && ascii::is_digit(source[p + 2]) {
            var end = p + 3;
            while end < source.len && ascii::is_digit(source[end]) { end++; }
            if end < source.len && source[end] == ':' {
                let closing = until(source, end + 1, '}');
                if closing >= 0 { p = closing + 1; continue; }
            }
        }
        p++;
    }
    -1
}

fn escaped(c: u8, choice: bool) -> bool {
    if choice { c == '\\' || c == '|' || c == ',' }
    else { c == '\\' || c == '}' || c == '$' }
}

fn literal(out: u8[>..]&, source: const u8[:], choice: bool = false) {
    var p = 0;
    while p < source.len {
        if source[p] == '\\' && p + 1 < source.len && escaped(source[p + 1], choice) { p++; }
        out.push(source[p]);
        p++;
    }
}

// An incomplete marker falls back to one literal '$'. Later tabstops in
// the same text remain valid even if the earlier marker was malformed.
fn marker(source: const u8[:], at: i64) -> Element, i64, bool {
    let literal = Element { kind: Kind.Text, a: at, b: at + 1, .. };
    if at + 1 >= source.len { return literal, at + 1, false; }
    let braced = source[at + 1] == '{';
    let a = at + (if braced { 2 } else { 1 });
    if a >= source.len || (!name_start(source[a]) && !ascii::is_digit(source[a])) {
        return literal, at + 1, false;
    }
    let variable = name_start(source[a]);
    var end = a + 1;
    while end < source.len && (ascii::is_digit(source[end]) || (variable && name_start(source[end]))) { end++; }
    var id = -1;
    if !variable {
        let number, ok = parse_int(source[a..end]);
        if !ok || number < 0 { return literal, at + 1, false; }
        id = number;
    }
    var elem = Element { kind: if variable { Kind.Variable } else { Kind.Stop }, a: a, b: end, id: id, .. };
    if !braced { return elem, end, false; }
    if end >= source.len { return literal, at + 1, false; }
    if source[end] == ':' {
        if !variable { elem.kind = Kind.Placeholder; }
        return elem, end + 1, true;
    }
    if source[end] == '|' && !variable {
        elem.kind = Kind.Choice;
        elem.first = end + 1;
        elem.last = until(source, end + 1, '|');
        if elem.last >= 0 && elem.last + 1 < source.len && source[elem.last + 1] == '}' {
            return elem, elem.last + 2, false;
        }
    } else if source[end] == '/' {
        elem.kind = Kind.Transform;
        elem.first = end + 1;
        elem.second = regex_delimiter(source, elem.first, false);
        if elem.second < 0 { return literal, at + 1, false; }
        elem.third = regex_delimiter(source, elem.second + 1, true);
        if elem.third < 0 { return literal, at + 1, false; }
        elem.last = elem.third + 1;
        while elem.last < source.len && source[elem.last] != '}' { elem.last++; }
        if elem.last < source.len { return elem, elem.last + 1, false; }
    } else if source[end] == '}' { return elem, end + 1, false; }
    return literal, at + 1, false;
}

fn parse(source: const u8[:], elements: Element[>..]&, max_elements: i64 = -1) -> bool {
    assert(elements.len == 0);
    if source.len == 0 { return false; }
    var open: i64[>..<] = [];
    var p = 0;
    var start = 0;
    fn flush(end: i64) {
        if end > start { elements.push(Element { kind: Kind.Text, a: start, b: end, past: elements.len + 1, .. }); }
    }
    while p < source.len {
        if max_elements >= 0 && elements.len >= max_elements { return false; }
        let c = source[p];
        if c == '\\' && p + 1 < source.len && escaped(source[p + 1], false) { p += 2; continue; }
        if c == '}' && open.len > 0 {
            flush(p);
            let idx = open.pop();
            elements[idx].past = elements.len;
            p++;
            start = p;
            continue;
        }
        if c != '$' { p++; continue; }
        flush(p);
        let parsed, after, nested = marker(source, p);
        if nested {
            if open.len >= 64 { return false; }
            open.push(elements.len);
        }
        var elem = parsed;
        elem.past = elements.len + 1;
        elements.push(elem);
        p = after;
        start = p;
    }
    flush(source.len);
    // Keep successfully parsed children while restoring each unclosed
    // opening to text. This avoids backtracking through nested defaults.
    while open.len > 0 {
        let i = open.pop();
        let elem = elements[i];
        var text = Element { kind: Kind.Text, a: elem.a - 2, b: elem.b + 1, past: i + 1, .. };
        if i + 1 < elements.len && elements[i + 1].kind == Kind.Text && elements[i + 1].a == text.b {
            text.b = elements[i + 1].b;
            text.past = elements[i + 1].past;
        }
        elements[i] = text;
    }
    true
}

fn choices<F>(source: const u8[:]) {
    var p = 0;
    loop {
        let comma = until(source, p, ',');
        let end = if comma < 0 { source.len } else { comma };
        var label: u8[>..] = [];
        literal(label, source[p..end], true);
        F(label[..]);
        if comma < 0 { break; }
        p = end + 1;
    }
}
