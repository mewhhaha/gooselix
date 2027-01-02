// helix-core/src/snippets/elaborate.rs
namespace snippet;

import std;
import dictionary;
import core.search.matcher;
import core.case_conversion;
import core.snippets.parser;

// The editor pattern compiler enables multiline mode by default.
fn compile_pattern(source: const u8[:], elem: Element, re: hxre::Program&) -> bool {
    let pattern = source[elem.first..elem.second];
    let opts = source[elem.third + 1..elem.last];
    var expr: u8[>..] = [];
    if find(opts, "m") < 0 { expr.append("(?-m)"); }
    if find(opts, "i") >= 0 { expr.append("(?i)"); }
    for i in pattern.len {
        if pattern[i] == '\\' && i + 1 < pattern.len && pattern[i + 1] == '/' { continue; }
        expr.push(pattern[i]);
    }
    var error: u8[>..] = [];
    hxre::compile(re, expr, false, false, error)
}

// A transform with an invalid pattern defines nothing, so that the next
// occurrence of the same tabstop takes its place.
fn define(source: const u8[:], elements: const Element[:], defs: dictionary<i64, i64>&, at: i64) {
    let id = elements[at].id;
    let first .= defs.get_or_insert(id, at);
    if first == at || elements[first].kind != Kind.Transform { return; }
    var re = hxre::Program {};
    if !compile_pattern(source, elements[first], re) { first = at; }
}

fn elaborate(source: const u8[:], elements: Element[>..]&) {
    var defs = dictionary<i64, i64> {};
    var final = false;
    // Helix elaborates the children of a placeholder before registering
    // that placeholder. The first definition wins, including a plain $1.
    var open: i64[>..] = [];
    var i = 0;
    while i < elements.len || open.len > 0 {
        if open.len > 0 && elements[open[open.len - 1]].past <= i {
            let at = open[open.len - 1];
            open.pop_n(1);
            define(source, elements, defs, at);
            continue;
        }
        let e = elements[i];
        if e.id == 0 { final = true; i = e.past; continue; }
        if e.id > 0 {
            if e.past > i + 1 { open.push(i); }
            else { define(source, elements, defs, i); }
        }
        i++;
    }
    for &element in elements {
        let d .= defs.get(element.id);
        if d { element.definition = d; }
    }
    if !final {
        elements.push(Element { kind: Kind.Stop, id: 0, a: 0, b: 0, past: elements.len + 1, .. });
    }
}

fn capture(out: u8[>..]&, cap: const u8[:], instruction: const u8[:]) {
    if instruction.len == 0 { out.append(cap); return; }
    if instruction == "/upcase" { hx::to_upper_case(cap, out); }
    else if instruction == "/downcase" { hx::to_lower_case_with(cap, out); }
    else if instruction == "/pascalcase" { hx::to_pascal_case(cap, out); }
    else if instruction == "/camelcase" { hx::to_camel_case(cap, out); }
    else if instruction == "/capitalize" {
        if cap.len > 0 {
            let ch, next = hx::decode_char(cap, 0);
            hx::append_uppercase(out, ch);
            out.append(cap[next..]);
        }
    } else if instruction[0] == '+' {
        if cap.len > 0 { literal(out, instruction[1..]); }
    } else if instruction[0] == '?' {
        let a, b, _ = split_once(instruction[1..], ':');
        literal(out, if cap.len == 0 { b } else { a });
    } else if cap.len == 0 {
        literal(out, if instruction[0] == '-' { instruction[1..] } else { instruction });
    }
}

fn replacement(out: u8[>..]&, fmt: const u8[:], text: const u8[:], slots: const i64[:]) {
    var p = 0;
    while p < fmt.len {
        if fmt[p] == '\\' && p + 1 < fmt.len && (fmt[p + 1] == '/' || fmt[p + 1] == '\\') {
            out.push(fmt[p + 1]);
            p += 2;
            continue;
        }
        if fmt[p] != '$' { out.push(fmt[p]); p++; continue; }
        let braced = p + 1 < fmt.len && fmt[p + 1] == '{';
        let a = p + (if braced { 2 } else { 1 });
        var b = a;
        while b < fmt.len && ascii::is_digit(fmt[b]) { b++; }
        if a == b { out.push('$'); p++; continue; }
        let idx, valid = parse_int(fmt[a..b]);
        var instruction: const u8[:] = fmt[..0];
        if braced {
            let end = until(fmt, b, '}');
            if end < 0 { out.push('$'); p++; continue; }
            if end > b && fmt[b] == ':' { instruction = fmt[b + 1..end]; }
            p = end + 1;
        } else { p = b; }
        if valid && idx >= 0 && idx < slots.len / 2 && slots[idx * 2] >= 0 &&
           slots[idx * 2 + 1] >= slots[idx * 2] {
            capture(out, text[slots[idx * 2]..slots[idx * 2 + 1]], instruction);
        } else { capture(out, "", instruction); }
    }
}

fn transform(out: u8[>..]&, source: const u8[:], elem: Element, input: const u8[:]) {
    let fmt = source[elem.second + 1..elem.third];
    let global = find(source[elem.third + 1..elem.last], "g") >= 0;
    var re = hxre::Program {};
    if !compile_pattern(source, elem, re) { out.append(input); return; }
    var last = 0;
    var state = hxre::Machine {};
    var it = hxre::Iter {};
    loop {
        let hit = hxre::next_match(re, state, input, it, input.len, true);
        if hit.start < 0 { break; }
        hxre::capture_slots(state, hit.trail, re.groups.len);
        state.slots[0] = hit.start;
        state.slots[1] = hit.end;
        out.append(input[last..hit.start]);
        replacement(out, fmt, input, state.slots);
        last = hit.end;
        if !global { break; }
    }
    out.append(input[last..]);
}
