// Unicode-aware predicates used by the search parser and match VM.
namespace hxre;

import std;
import dictionary;
import core.chars;
import core.search.unicode;
import core.search.program;

const WORD = 0;
const SPACE = 1;
const DIGIT = 2;
const ANY = 3;

fn unicode_contains(prop: i64, ch: i64) -> bool {
    if ch < 0 { return false; }
    if prop < 0 {
        let i = hx::table_index(regex_ucd::AGE_START, ch);
        return i >= 0 && regex_ucd::AGE[i] <= -prop;
    }
    let a = regex_ucd::OFFSETS[prop];
    let b = regex_ucd::OFFSETS[prop+1];
    let i = hx::table_index(regex_ucd::BOUNDARIES[a..b], ch);
    return (i & 1) == 0;
}

fn word_char(ch: i64, ascii_only: bool) -> bool {
    if ch < 128 { return ch >= 0 && hx::char_is_word(ch); }
    return !ascii_only && unicode_contains(WORD, ch);
}

// What an assertion can ask about the scalar on either side of it.
const SIDE_EDGE = 1;
const SIDE_LF = 2;
const SIDE_CR = 4;
const SIDE_WORD = 8;
const SIDE_ASCII_WORD = 16;
const SIDE_INVALID = 32;

// The questions of one kind of assertion.
fn sides_of(predicate: i64, flags: i64) -> i64 {
    if predicate <= END_TEXT { return SIDE_EDGE; }
    if predicate <= END_LINE { return SIDE_EDGE | (if (flags & MULTILINE) != 0 { SIDE_LF|SIDE_CR } else { 0 }); }
    return if (flags & ASCII) != 0 { SIDE_ASCII_WORD } else { SIDE_WORD|SIDE_INVALID };
}

fn scalar_side(ch: i64, looks: i64) -> i64 {
    var side = if ch == '\n' { SIDE_LF } else if ch == '\r' { SIDE_CR } else { 0 };
    if (looks & SIDE_WORD) != 0 && word_char(ch, false) { side |= SIDE_WORD; }
    if (looks & SIDE_ASCII_WORD) != 0 && word_char(ch, true) { side |= SIDE_ASCII_WORD; }
    side & looks
}

fn holds(predicate: i64, flags: i64, left: i64, right: i64) -> bool {
    if predicate == BEGIN_TEXT { return (left & SIDE_EDGE) != 0; }
    if predicate == END_TEXT { return (right & SIDE_EDGE) != 0; }
    let crlf = (flags & CRLF) != 0;
    if predicate == BEGIN_LINE {
        if (left & SIDE_EDGE) != 0 { return true; }
        if (flags & MULTILINE) == 0 { return false; }
        return (left & SIDE_LF) != 0 || (crlf && (left & SIDE_CR) != 0 && (right & SIDE_LF) == 0);
    }
    if predicate == END_LINE {
        if (right & SIDE_EDGE) != 0 { return true; }
        if (flags & MULTILINE) == 0 { return false; }
        if !crlf { return (right & SIDE_LF) != 0; }
        return (right & SIDE_CR) != 0 || ((right & SIDE_LF) != 0 && (left & SIDE_CR) == 0);
    }
    // A byte expression can stop inside a scalar. A missing UTF-8
    // character is not a word character, but Unicode negative and
    // half-boundaries also require valid bytes on the tested side.
    if (flags & ASCII) == 0 {
        if (left & SIDE_INVALID) != 0 && (predicate == NOT_BOUNDARY || predicate == BEGIN_HALF) { return false; }
        if (right & SIDE_INVALID) != 0 && (predicate == NOT_BOUNDARY || predicate == END_HALF) { return false; }
    }
    let word = if (flags & ASCII) != 0 { SIDE_ASCII_WORD } else { SIDE_WORD };
    let a = (left & word) != 0;
    let b = (right & word) != 0;
    return match predicate {
        BOUNDARY => a != b,
        NOT_BOUNDARY => a == b,
        BEGIN_WORD => !a && b,
        END_WORD => a && !b,
        BEGIN_HALF => !a,
        END_HALF => !b,
        _ => false,
    };
}

fn side_before(text: const u8[:], at: i64, looks: i64) -> i64 {
    if at == 0 { return SIDE_EDGE & looks; }
    let first = hx::prev_char(text[..at], at);
    if text[first] >= 128 && first+1 == at { return SIDE_INVALID & looks; }
    scalar_side(hx::char_at(text[..at], first), looks)
}

fn side_after(text: const u8[:], at: i64, looks: i64) -> i64 {
    if at == text.len { return SIDE_EDGE & looks; }
    let ch, past = hx::decode_char(text, at);
    if text[at] >= 128 && past == at+1 { return SIDE_INVALID & looks; }
    scalar_side(ch, looks)
}

// An assertion always sees the whole document, also if the search is limited
// to a part of it.
fn check_assertion(text: const u8[:], at: i64, predicate: i64, flags: i64) -> bool {
    let looks = sides_of(predicate, flags);
    holds(predicate, flags, side_before(text, at, looks), side_after(text, at, looks))
}

const POSIX_NAMES: const u8[:][14] = [
    "alnum", "alpha", "ascii", "blank", "cntrl", "digit", "graph",
    "lower", "print", "punct", "space", "upper", "word", "xdigit",
];

fn posix_matches(id: i64, ch: i64) -> bool {
    if ch < 0 || ch >= 128 { return false; }
    return match id {
        0 => hx::char_is_alphabetic(ch) || hx::char_is_numeric(ch),
        1 => hx::char_is_alphabetic(ch),
        2 => true,
        3 => ch == ' ' || ch == '\t',
        4 => ch <= 31 || ch == 127,
        5 => ch >= '0' && ch <= '9',
        6 => ch >= '!' && ch <= '~',
        7 => hx::char_is_lowercase(ch),
        8 => ch >= ' ' && ch <= '~',
        9 => hx::char_is_punctuation(ch),
        10 => hx::char_is_space(ch),
        11 => hx::char_is_uppercase(ch),
        12 => hx::char_is_word(ch),
        13 => ascii::hex_value(ch as u8) >= 0,
        _ => false,
    };
}

fn property(id: i64) -> Member { Member { kind: Test.Property, a: id, .. } }
fn char_range(a: i64, b: i64) -> Member { Member { kind: Test.Range, a: a, b: b, .. } }

// UAX #44 loose matching. Match the property and value separately to
// handle optional "Is" prefixes on either side of a separator.
fn normalize_property(text: const u8[:], out: u8[>..]&) {
    let prefix = text.len >= 2 && (text[0] | 32) == 'i' && (text[1] | 32) == 's';
    let first = out.len;
    for ch in text[if prefix { 2 } else { 0 }..] {
        if ch != '_' && ch != '-' && ch != ' ' && ch < 128 { out.push(hx::simple_case_fold(ch) as u8); }
    }
    if prefix && out[first..] == "c" { out.pop_n(1); out.append("isc"); }
}

fn unicode_property(p: Program&, src: const u8[:]) -> Member {
    var name: u8[>..] = [];
    var offset = 0;
    var negate = false;
    for c, i in src {
        if c != '=' && c != ':' { continue; }
        negate = i > 0 && src[i-1] == '!' && c == '=';
        normalize_property(src[..if negate { i-1 } else { i }], name);
        name.push('=');
        offset = i+1;
        break;
    }
    normalize_property(src[offset..], name);
    var a = 0;
    var b = regex_ucd::ALIASES.len;
    while a < b {
        let mid = (a+b)/2;
        let cmp = compare(regex_ucd::ALIASES[mid], name);
        if cmp < 0 { a = mid+1; }
        else if cmp > 0 { b = mid; }
        else {
            var value = property(regex_ucd::PROPERTY[mid]);
            value.invert = negate;
            return value;
        }
    }
    fail(p, "unknown Unicode class");
    return property(ANY);
}

fn next_fold(ch: i64) -> i64 {
    return hx::case_mapping(ch, regex_ucd::FOLD_FROM, regex_ucd::FOLD_TO);
}

// Canonical representatives for Unicode simple-fold equivalence classes.
// ASCII letters always canonicalize to lowercase for literal searches.
fn fold(ch: i64, flags: i64) -> i64 {
    if (flags & IGNORE_CASE) == 0 { return ch; }
    if ch < 128 { return hx::simple_case_fold(ch); }
    if (flags & ASCII) != 0 { return ch; }
    var canonical = ch;
    var other = next_fold(ch);
    while other != ch {
        if other < 128 { return hx::simple_case_fold(other); }
        canonical = min(canonical, other);
        other = next_fold(other);
    }
    return canonical;
}

// Resolve unions, intersections, subtraction, complements and simple folds
// once per class. This avoids walking the syntax tree for every input scalar.
fn class_contains(p: const Program&, index: i64, ch: i64) -> bool {
    if ch < 0 { return false; }
    if ch < 128 { return (p.sets[index].mask[ch>>6] & (1 << (ch&63))) != 0; }
    var a = p.sets[index].first;
    var b = p.sets[index].past;
    while a < b {
        let mid = (a+b)/2;
        let span = p.ranges[mid];
        if ch < span.low { b = mid; }
        else if ch >= span.high { a = mid+1; }
        else { return true; }
    }
    false
}

fn union_ranges(ranges: Interval[>..]&, base: i64) {
    if base+1 >= ranges.len { return; }
    sort(ranges[base..]) { a, b => a.low < b.low };
    var out = base;
    for i in base+1..ranges.len {
        let span = ranges[i];
        if span.low <= ranges[out].high {
            if span.high > ranges[out].high { ranges[out].high = span.high; }
        } else {
            out += 1;
            ranges[out] = span;
        }
    }
    ranges.pop_n(ranges.len-out-1);
}

fn replace_ranges(ranges: Interval[>..]&, base: i64, start: i64) {
    let count = ranges.len-start;
    if count > 0 { ranges[base..base+count].move_from(ranges[start..]); }
    ranges.pop_n(start-base);
}

fn invert_ranges(ranges: Interval[>..]&, base: i64, limit: i64) {
    var start = 0;
    let end = ranges.len;
    for i in base..end {
        let span = ranges[i];
        if start < span.low { ranges.push(Interval { low: start, high: span.low }); }
        start = span.high;
    }
    if start < limit { ranges.push(Interval { low: start, high: limit }); }
    replace_ranges(ranges, base, end);
}

// Sweep both sorted operands in order, toggling membership at each endpoint.
fn combine_ranges(ranges: Interval[>..]&, base: i64, mid: i64, op: Test) {
    let end = ranges.len;
    var i = base;
    var j = mid;
    var left = false;
    var right = false;
    var start = -1;
    while i < mid || j < end {
        let a = if i == mid { 0x110001 } else if left { ranges[i].high } else { ranges[i].low };
        let b = if j == end { 0x110001 } else if right { ranges[j].high } else { ranges[j].low };
        let at = min(a, b);
        if a == at {
            if left { i += 1; }
            left = !left;
        }
        if b == at {
            if right { j += 1; }
            right = !right;
        }
        let accept = if op == Test.Intersect { left && right }
                     else if op == Test.Subtract { left && !right } else { left != right };
        if accept && start < 0 { start = at; }
        else if !accept && start >= 0 {
            ranges.push(Interval { low: start, high: at });
            start = -1;
        }
    }
    replace_ranges(ranges, base, end);
}

fn fold_ranges(ranges: Interval[>..]&, base: i64, ascii_only: bool) {
    let end = ranges.len;
    for i in base..end {
        let span = ranges[i];
        var k = hx::table_index(regex_ucd::FOLD_FROM, span.low-1)+1;
        while k < regex_ucd::FOLD_FROM.len && regex_ucd::FOLD_FROM[k] < span.high {
            let ch = regex_ucd::FOLD_FROM[k];
            var other = regex_ucd::FOLD_TO[k];
            while other != ch {
                if (other < span.low || other >= span.high) && (!ascii_only || other < 128) {
                    ranges.push(Interval { low: other, high: other+1 });
                }
                other = next_fold(other) as i32;
            }
            k += 1;
        }
    }
    if end != ranges.len { union_ranges(ranges, base); }
}

fn property_ranges(ranges: Interval[>..]&, prop: i64, limit: i64) {
    if prop >= 0 {
        var i = regex_ucd::OFFSETS[prop];
        let end = regex_ucd::OFFSETS[prop+1];
        while i < end && regex_ucd::BOUNDARIES[i] < limit {
            let high: i64 = regex_ucd::BOUNDARIES[i+1];
            ranges.push(Interval { low: regex_ucd::BOUNDARIES[i], high: min(limit, high) });
            i += 2;
        }
    } else {
        var start = -1;
        for ch, i in regex_ucd::AGE_START {
            let inside = regex_ucd::AGE[i] <= -prop;
            if inside && start < 0 { start = ch; }
            if !inside && start >= 0 {
                ranges.push(Interval { low: start, high: ch });
                start = -1;
            }
        }
        if start >= 0 { ranges.push(Interval { low: start, high: limit }); }
    }
}

recursive fn compile_class(members: const Member[:], index: i64, flags: i64, ranges: Interval[>..]&) {
    let base = ranges.len;
    let m = members[index];
    let limit = if (flags & BYTE_MATCH) != 0 { 256 } else if (flags & ASCII) != 0 { 128 } else { 0x110000 };
    if m.kind == Test.Union {
        var i = m.a;
        var threshold = 16384;
        // A Unicode property can represent hundreds of disjoint ranges.
        // Expand each property once per union, including aliases. Keep
        // negated forms separate and handle a complete pair immediately.
        var seen: u64[16] = [0;16];
        while i >= 0 {
            let item = members[i];
            if item.kind == Test.Property {
                // Negative IDs represent age properties. Unfamiliar IDs
                // outside the bitmap still take the ordinary path.
                let id = if item.a < 0 { regex_ucd::OFFSETS.len-item.a } else { item.a };
                let key = 2*id+(if item.invert { 1 } else { 0 });
                if key < seen.len*64 {
                    let at = key/64;
                    let bit: u64 = 1 << (key&63);
                    if (seen[at]&bit) != 0 { i = item.next; continue; }
                    if (seen[at] & (1 << ((key^1)&63))) != 0 {
                        ranges.pop_n(ranges.len-base);
                        ranges.push(Interval { low: 0, high: limit });
                        break;
                    }
                    seen[at] |= bit;
                }
            }
            if item.kind == Test.Range && !item.invert && (flags & IGNORE_CASE) == 0 {
                if item.a <= item.b { ranges.push(Interval { low: item.a, high: item.b+1 }); }
            } else {
                compile_class(members, i, flags, ranges);
            }
            // Bound temporary storage for large properties, but avoid
            // re-sorting a large disjoint set after each added scalar.
            if ranges.len-base > threshold {
                union_ranges(ranges, base);
                threshold = max(16384, 2*(ranges.len-base));
            }
            i = members[i].next;
        }
        union_ranges(ranges, base);
    } else if m.kind == Test.Intersect || m.kind == Test.Subtract || m.kind == Test.Xor {
        compile_class(members, m.a, flags, ranges);
        let mid = ranges.len;
        compile_class(members, m.b, flags, ranges);
        combine_ranges(ranges, base, mid, m.kind);
    } else {
        var insensitive = (flags & IGNORE_CASE) != 0;
        if m.kind == Test.Range {
            if m.a <= m.b { ranges.push(Interval { low: m.a, high: m.b+1 }); }
        } else if m.kind == Test.Property {
            property_ranges(ranges, m.a, if (flags & ASCII) != 0 { 128 } else { limit });
            if m.a >= WORD && m.a <= ANY { insensitive = false; }
        } else {
            var start = -1;
            for ch in 129 {
                if posix_matches(m.a, ch) {
                    if start < 0 { start = ch; }
                } else if start >= 0 {
                    ranges.push(Interval { low: start, high: ch });
                    start = -1;
                }
            }
        }
        if insensitive { fold_ranges(ranges, base, (flags & ASCII) != 0); }
    }
    if m.invert { invert_ranges(ranges, base, limit); }
}

// Distinct occurrences of [\w\d] would each create hundreds of
// intervals. Intern equivalent bracketed operands before emitting ops.
// Keep mode flags in the key because extended syntax, folding and
// Unicode mode can change the meaning of an identical source slice.
fn share_classes(p: Program&, src: const u8[:]) {
    const MODES = ASCII | BYTE_MATCH | EXTENDED | IGNORE_CASE;
    var classes = dictionary<u64, i64> {};
    for i in p.nodes.len {
        let node = p.nodes[i];
        if node.kind != Kind.Class || node.low >= node.high { continue; }
        let text = src[node.low..node.high];
        let mode = node.flags & MODES;
        let key = hash_mix(hash(text)^(mode as u64));
        let j: i64 = classes.get_or_insert(key, i);
        if i == j { continue; }
        let prev = p.nodes[j];
        // Verify the exact bytes and flags before reusing a member.
        if (prev.flags&MODES) == mode && src[prev.low..prev.high] == text {
            p.nodes[i].value = prev.value;
        }
    }
}

fn compile_classes(p: Program&) -> bool {
    var properties = dictionary<i64, i64> {};
    for i in p.ops.len {
        let op = p.ops[i];
        if op.kind != Kind.Class { continue; }
        let index = op.value;
        let item = p.members[index];
        // Repetitions share the parsed operand. Repeated property escapes
        // such as \w\w have different operands but share the same intervals.
        if item.compiled < 0 && item.kind == Test.Property && p.members.len > 1 {
            let mode = op.flags & (ASCII | BYTE_MATCH | IGNORE_CASE);
            let key = (item.a << 10) | mode | (if item.invert { 2 } else { 0 });
            let id: i64 = properties.get_or_insert(key, p.sets.len);
            if id < p.sets.len { p.members[index].compiled = id; }
        }
        if p.members[index].compiled < 0 {
            let first = p.ranges.len;
            compile_class(p.members, index, op.flags, p.ranges);
            if p.ranges.len > MAX_RANGES { fail_size(p); return false; }
            var set = CharSet { first: first, past: p.ranges.len, .. };
            for span in p.ranges[first..] {
                if span.low >= 128 { break; }
                for ch in span.low..min(128, span.high) { set.mask[ch>>6] |= 1 << (ch&63); }
            }
            p.members[index].compiled = p.sets.len;
            p.sets.push(set);
        }
        p.ops[i].value = p.members[index].compiled;
    }
    true
}

fn consumes(p: const Program&, op: Op, ch: i64) -> bool {
    if op.kind == Kind.Literal { return op.value == fold(ch, op.flags); }
    if op.kind == Kind.Dot {
        return (op.flags & DOT_ALL) != 0 || (ch != '\n' && ((op.flags & CRLF) == 0 || ch != '\r'));
    }
    if op.kind == Kind.Class { return class_contains(p, op.value, ch); }
    return false;
}
