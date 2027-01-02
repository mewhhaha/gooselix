// The size of a pattern depends on the simplified expression, not on the
// parse tree: a literal joins its neighbors, an alternation of characters
// becomes a class and a common prefix leaves its branches. This follows
// the smart constructors in regex-syntax/src/hir/mod.rs. Only patterns
// near the size limit are simplified. See LICENSE.regex.
namespace hxre;

import std;
import core.chars;
import core.search.classes;
import core.search.program;

enum Term { Empty, Literal, Class, Look, Repeat, Capture, Concat, Alternation }

struct Hir {
    kind: Term,
    // Literal bytes, character ranges or children.
    first: i64 = 0,
    past: i64 = 0,
    // Assertion, capture group, or the byte mode of a class.
    value: i64 = 0,
    low: i64 = 1,
    high: i64 = 1,
    greedy: bool = true,
    // The minimum length is unknown (-1) if a part can never match.
    // Otherwise only the distinction between empty and not matters.
    shortest: i64 = 0,
    zero_width: bool = false,
    at_start: bool = false,
    at_end: bool = false,
    // Shared UTF-8 suffixes make the cost of a class depend on the states
    // before it. Every other term has a fixed forward and reverse size.
    variable: bool = false,
    states: i64[2] = [-1;2],
    extra: i64[2] = [0;2],
}

root struct Simplifier {
    terms: Hir[>..] = [],
    children: i64[>..] = [],
    bytes: u8[>..] = [],
    // A class is compiled once. Equal brackets share a parsed member. The
    // few distinct property escapes are listed by property and mode.
    classes: i64[>..] = [],
    properties: Property[>..] = [],
    // Parts of the sequences and alternations that are still open.
    stack: i64[>..] = [],
}

fn add_term(h: Simplifier&, term: Hir) -> i64 {
    h.terms.push(term);
    h.terms.len-1
}

fn empty_term(h: Simplifier&) -> i64 { add_term(h, Hir { kind: Term.Empty, zero_width: true, .. }) }

fn literal_term(h: Simplifier&, first: i64) -> i64 {
    add_term(h, Hir { kind: Term.Literal, first: first, past: h.bytes.len, shortest: 1, .. })
}

fn ascii_class(p: const Program&, term: Hir) -> bool {
    term.first == term.past || p.ranges[term.past-1].high <= 128
}

// Takes the ranges at the end of the program's table.
fn class_term(p: Program&, h: Simplifier&, first: i64, byte: bool) -> i64 {
    let size = p.ranges.len-first;
    if size == 1 && p.ranges[first].high == p.ranges[first].low+1 {
        let ch = p.ranges.pop().low;
        let start = h.bytes.len;
        if byte { h.bytes.push(ch as u8); } else { push_utf8(h.bytes, ch); }
        return literal_term(h, start);
    }
    var term = Hir { kind: Term.Class, first: first, past: p.ranges.len, shortest: 1, .. };
    // Hir::fail is an empty class of bytes in either mode.
    term.value = if byte || size == 0 { 1 } else { 0 };
    if size == 0 { term.shortest = -1; }
    term.variable = term.value == 0 && !ascii_class(p, term);
    add_term(h, term)
}

fn repeat_term(h: Simplifier&, child: i64, low: i64, high: i64, greedy: bool) -> i64 {
    let sub = h.terms[child];
    var least = low;
    var most = high;
    if sub.zero_width { least = min(low, 1); most = if high < 0 { 1 } else { min(high, 1) }; }
    if most == 0 { return empty_term(h); }
    if least == 1 && most == 1 { return child; }
    let first = h.children.len;
    h.children.push(child);
    add_term(h, Hir {
        kind: Term.Repeat, first: first, past: first+1, low: least, high: most, greedy: greedy,
        shortest: if sub.shortest < 0 { -1 } else { min(sub.shortest, least) },
        zero_width: sub.zero_width, variable: sub.variable,
        at_start: sub.at_start && least > 0, at_end: sub.at_end && least > 0, ..
    })
}

fn capture_term(h: Simplifier&, child: i64, group: i64) -> i64 {
    let sub = h.terms[child];
    let first = h.children.len;
    h.children.push(child);
    add_term(h, Hir {
        kind: Term.Capture, first: first, past: first+1, value: group, shortest: sub.shortest,
        zero_width: sub.zero_width, variable: sub.variable, at_start: sub.at_start, at_end: sub.at_end, ..
    })
}

fn concat_term(h: Simplifier&, parts: const i64[:]) -> i64 {
    var flat: i64[>..] = [];
    for id in parts {
        let term = h.terms[id];
        if term.kind == Term.Concat { flat.append(h.children[term.first..term.past]); }
        else if term.kind != Term.Empty { flat.push(id); }
    }
    // Merge runs of literals in place.
    var size = 0;
    var at = 0;
    while at < flat.len {
        let start = at;
        at += 1;
        if h.terms[flat[start]].kind == Term.Literal {
            while at < flat.len && h.terms[flat[at]].kind == Term.Literal { at += 1; }
        }
        flat[size] = flat[start];
        if at-start > 1 {
            let first = h.bytes.len;
            for id in flat[start..at] {
                let run = h.terms[id];
                for i in run.first..run.past { h.bytes.push(h.bytes[i]); }
            }
            flat[size] = literal_term(h, first);
        }
        size += 1;
    }
    flat.pop_n(flat.len-size);
    if flat.len == 0 { return empty_term(h); }
    if flat.len == 1 { return flat[0]; }

    let first = h.children.len;
    h.children.append(flat);
    var term = Hir { kind: Term.Concat, first: first, past: h.children.len, zero_width: true, .. };
    for id in flat {
        let sub = h.terms[id];
        if term.shortest >= 0 { term.shortest = if sub.shortest < 0 { -1 } else { max(term.shortest, sub.shortest) }; }
        if term.zero_width { term.at_start = term.at_start || sub.at_start; }
        // An assertion is a suffix until something later has a width.
        term.at_end = sub.at_end || (sub.zero_width && term.at_end);
        term.zero_width = term.zero_width && sub.zero_width;
        term.variable = term.variable || sub.variable;
    }
    add_term(h, term)
}

recursive fn same_term(p: const Program&, h: const Simplifier&, left: i64, right: i64) -> bool {
    if left == right { return true; }
    let a = h.terms[left];
    let b = h.terms[right];
    if a.kind != b.kind || a.value != b.value || a.low != b.low || a.high != b.high ||
       a.greedy != b.greedy || a.past-a.first != b.past-b.first { return false; }
    if a.kind == Term.Literal { return h.bytes[a.first..a.past] == h.bytes[b.first..b.past]; }
    if a.kind == Term.Class { return p.ranges[a.first..a.past] == p.ranges[b.first..b.past]; }
    for i in a.past-a.first {
        if !same_term(p, h, h.children[a.first+i], h.children[b.first+i]) { return false; }
    }
    true
}

fn scalar_literal(text: const u8[:]) -> i64 {
    if text.len > 4 || !hx::valid_utf8(text) || hx::next_char(text, 0) != text.len { return -1; }
    hx::char_at(text, 0)
}

// An alternation of single characters or classes is a class. Bytes above
// 127 cannot be joined with characters outside ASCII.
fn joined_class(p: Program&, h: Simplifier&, arms: const i64[:]) -> i64 {
    let kind = h.terms[arms[0]].kind;
    if kind != Term.Literal && kind != Term.Class { return -1; }
    for byte in [false, true] {
        let first = p.ranges.len;
        var joined = true;
        for id in arms {
            let term = h.terms[id];
            joined = term.kind == kind;
            if !joined { break; }
            if kind == Term.Class {
                joined = (term.value == 1) == byte || ascii_class(p, term);
                if !joined { break; }
                for i in term.first..term.past { p.ranges.push(p.ranges[i]); }
                continue;
            }
            let text = h.bytes[term.first..term.past];
            var ch = -1;
            if !byte { ch = scalar_literal(text); }
            else if text.len == 1 { ch = text[0]; }
            joined = ch >= 0;
            if !joined { break; }
            p.ranges.push(Interval { low: ch, high: ch+1 });
        }
        if joined {
            union_ranges(p.ranges, first);
            return class_term(p, h, first, byte);
        }
        p.ranges.pop_n(p.ranges.len-first);
    }
    -1
}

fn common_prefix(p: const Program&, h: const Simplifier&, arms: const i64[:]) -> i64 {
    let head = h.terms[arms[0]];
    var size = head.past-head.first;
    for id in arms {
        let term = h.terms[id];
        if term.kind != Term.Concat { return 0; }
        size = min(size, term.past-term.first);
        for i in size {
            if !same_term(p, h, h.children[head.first+i], h.children[term.first+i]) { size = i; break; }
        }
        if size == 0 { break; }
    }
    size
}

fn alternation_term(p: Program&, h: Simplifier&, parts: const i64[:]) -> i64 {
    var prefix: i64[>..] = [];
    var tails: i64[>..] = [];
    tails.append(parts);
    loop {
        var arms: i64[>..] = [];
        for id in tails {
            let term = h.terms[id];
            if term.kind == Term.Alternation { arms.append(h.children[term.first..term.past]); }
            else { arms.push(id); }
        }
        var result = if arms.len == 1 { arms[0] } else { joined_class(p, h, arms) };
        let shared = if result < 0 { common_prefix(p, h, arms) } else { 0 };
        if shared == 0 {
            if result < 0 { result = branches(h, arms); }
            prefix.push(result);
            return concat_term(h, prefix);
        }
        for i in shared { prefix.push(h.children[h.terms[arms[0]].first+i]); }
        tails.clear();
        for arm in arms {
            let term = h.terms[arm];
            var tail: i64[>..] = [];
            tail.append(h.children[term.first+shared..term.past]);
            tails.push(concat_term(h, tail));
        }
    }
}

fn branches(h: Simplifier&, arms: const i64[:]) -> i64 {
    let first = h.children.len;
    h.children.append(arms);
    var term = Hir {
        kind: Term.Alternation, first: first, past: h.children.len,
        shortest: 1, zero_width: true, at_start: true, at_end: true, ..
    };
    for id in arms {
        let sub = h.terms[id];
        term.shortest = min(term.shortest, sub.shortest);
        term.zero_width = term.zero_width && sub.zero_width;
        term.at_start = term.at_start && sub.at_start;
        term.at_end = term.at_end && sub.at_end;
        term.variable = term.variable || sub.variable;
    }
    add_term(h, term)
}

// A folded literal is a class unless it has no other case.
fn character_term(p: Program&, h: Simplifier&, ch: i64, flags: i64) -> i64 {
    let byte = (flags & BYTE_MATCH) != 0;
    let first = p.ranges.len;
    p.ranges.push(Interval { low: ch, high: ch+1 });
    if (flags & IGNORE_CASE) != 0 && ((flags & ASCII) == 0 || ch < 128) {
        fold_ranges(p.ranges, first, (flags & ASCII) != 0);
    }
    class_term(p, h, first, byte || ((flags & ASCII) != 0 && ch < 128))
}

struct Property { key: i64, term: i64 }

fn named_class(p: Program&, h: Simplifier&, node: Node) -> i64 {
    if h.classes.len == 0 { h.classes.resize(p.members.len, -1); }
    if h.classes[node.value] >= 0 { return h.classes[node.value]; }
    let item = p.members[node.value];
    let mode = node.flags & (ASCII|BYTE_MATCH|IGNORE_CASE);
    let key = (item.a << 10) | mode | (if item.invert { 2 } else { 0 });
    if item.kind == Test.Property {
        for known in h.properties { if known.key == key { return known.term; } }
    }
    let first = p.ranges.len;
    compile_class(p.members, node.value, node.flags, p.ranges);
    let term = class_term(p, h, first, (mode & (BYTE_MATCH|ASCII)) != 0);
    if item.kind == Test.Property { h.properties.push(Property { key: key, term: term }); }
    h.classes[node.value] = term;
    return term;
}

fn dot_term(p: Program&, h: Simplifier&, flags: i64) -> i64 {
    let byte = (flags & BYTE_MATCH) != 0;
    let first = p.ranges.len;
    if (flags & DOT_ALL) == 0 {
        p.ranges.push(Interval { low: '\n', high: '\n'+1 });
        if (flags & CRLF) != 0 { p.ranges.push(Interval { low: '\r', high: '\r'+1 }); }
    }
    invert_ranges(p.ranges, first, if byte { 256 } else { 0x110000 });
    class_term(p, h, first, byte)
}

fn look_term(h: Simplifier&, assertion: i64, flags: i64) -> i64 {
    // The multiline and CRLF modes make distinct line anchors, and
    // without them ^ and $ are the same as \A and \z.
    var look = assertion;
    if look == BEGIN_LINE || look == END_LINE {
        if (flags & MULTILINE) == 0 { look -= BEGIN_LINE; }
        else if (flags & CRLF) != 0 { look |= CRLF << 8; }
    } else if look >= BOUNDARY { look |= (flags & ASCII) << 8; }
    add_term(h, Hir {
        kind: Term.Look, value: look, zero_width: true, at_start: look == BEGIN_TEXT, at_end: look == END_TEXT, ..
    })
}

fn atom_term(p: Program&, h: Simplifier&, node: Node) -> i64 {
    match node.kind {
        Literal => character_term(p, h, node.value, node.flags),
        Class => named_class(p, h, node),
        Dot => dot_term(p, h, node.flags),
        _ => look_term(h, node.value, node.flags),
    }
}

// Parser lists hold their items in reverse.
fn close_list(p: Program&, h: Simplifier&, base: i64, choice: bool) -> i64 {
    var parts: i64[>..] = [];
    parts.append(h.stack[base..]);
    h.stack.pop_n(h.stack.len-base);
    parts.reverse();
    return if choice { alternation_term(p, h, parts) } else { concat_term(h, parts) };
}

recursive fn simplify(p: Program&, h: Simplifier&, head: i64) -> i64 {
    let base = h.stack.len;
    var id = head;
    while id >= 0 {
        if !has_room(p, h.terms) { fail_size(p); break; }
        let node = p.nodes[id];
        id = node.next;
        var term = -1;
        match node.kind {
            Group => {
                term = simplify(p, h, node.value);
                if node.group > 0 { term = capture_term(h, term, node.group); }
            },
            Repeat => {
                term = simplify(p, h, node.value);
                term = repeat_term(h, term, node.low, node.high, node.greedy);
            },
            Choice => {
                let arms = h.stack.len;
                var arm = node.value;
                while arm >= 0 && p.error.len == 0 {
                    term = simplify(p, h, p.nodes[arm].value);
                    h.stack.push(term);
                    arm = p.nodes[arm].next;
                }
                term = close_list(p, h, arms, true);
            },
            _ => { term = atom_term(p, h, node); },
        }
        h.stack.push(term);
    }
    close_list(p, h, base, false)
}
