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

fn until(source: const u8[:], at: i64, delimiter: u8, nested: bool) -> i64 {
    var p = at;
    var depth = 0;
    while p < source.len {
        let c = source[p];
        if c == '\\' { p += 2; continue; }
        if c == delimiter && depth == 0 { return p; }
        if nested {
            if c == '{' { depth++; }
            if c == '}' {
                if depth == 0 { return -1; }
                depth--;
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

fn parse(source: const u8[:], elements: Element[>..]&) -> bool {
    assert(elements.len == 0);
    var open: i64[>..<] = [];
    var p = 0;
    var start = 0;
    fn flush(end: i64) {
        if end > start { elements.push(Element { kind: Kind.Text, a: start, b: end, past: elements.len + 1, .. }); }
    }
    while p < source.len {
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
        if c != '$' || p + 1 == source.len { p++; continue; }
        let braced = source[p + 1] == '{';
        let a = p + (if braced { 2 } else { 1 });
        if a >= source.len || (!name_start(source[a]) && !ascii::is_digit(source[a])) { p++; continue; }
        let variable = name_start(source[a]);
        var end = a + 1;
        while end < source.len && (ascii::is_digit(source[end]) || (variable && name_start(source[end]))) { end++; }
        var id = -1;
        if !variable {
            let number, ok = parse_int(source[a..end]);
            if !ok || number < 0 { return false; }
            id = number;
        }
        flush(p);
        var elem = Element {
            kind: if variable { Kind.Variable } else { Kind.Stop },
            a: a, b: end, id: id, past: elements.len + 1, ..
        };
        p = end;
        if braced {
            if p >= source.len { return false; }
            if source[p] == ':' {
                if open.len >= 64 { return false; }
                if !variable { elem.kind = Kind.Placeholder; }
                open.push(elements.len);
                p++;
            } else if source[p] == '|' && !variable {
                elem.kind = Kind.Choice;
                elem.first = p + 1;
                elem.last = until(source, p + 1, '|', false);
                if elem.last < 0 || elem.last + 1 >= source.len || source[elem.last + 1] != '}' { return false; }
                p = elem.last + 2;
            } else if source[p] == '/' {
                elem.kind = Kind.Transform;
                elem.first = p + 1;
                elem.second = until(source, elem.first, '/', false);
                if elem.second < 0 { return false; }
                elem.third = until(source, elem.second + 1, '/', true);
                if elem.third < 0 { return false; }
                elem.last = until(source, elem.third + 1, '}', false);
                if elem.last < 0 { return false; }
                p = elem.last + 1;
            } else if source[p] == '}' { p++; }
            else { return false; }
        }
        elements.push(elem);
        start = p;
    }
    flush(source.len);
    open.len == 0
}

fn choices<F>(source: const u8[:]) {
    var p = 0;
    loop {
        let comma = until(source, p, ',', false);
        let end = if comma < 0 { source.len } else { comma };
        var label: u8[>..] = [];
        literal(label, source[p..end], true);
        F(label[..]);
        if comma < 0 { break; }
        p = end + 1;
    }
}
