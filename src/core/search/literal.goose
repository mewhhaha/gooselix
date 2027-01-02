// Text that every match contains. Looking for it with eight bytes at a time
// passes over most of a document before the matcher has to start.
namespace hxre;

import std;
import binary;
import stdx.byte_lanes;
import core.chars;
import core.search.classes;
import core.search.program;

fn joined(a: Extent, b: Extent) -> Extent {
    Extent { bytes: if a.bytes < 0 || b.bytes < 0 { -1 } else { a.bytes+b.bytes }, breaks: a.breaks || b.breaks }
}

fn repeated_extent(one: Extent, times: i64) -> Extent {
    if times == 0 { return Extent {}; }
    let bytes = if one.bytes == 0 { 0 } else if one.bytes < 0 || times < 0 || times > 65536 { -1 } else { one.bytes*times };
    Extent { bytes: bytes, breaks: one.breaks }
}

fn atom_extent(p: const Program&, node: Node) -> Extent {
    if node.kind == Kind.Look { return Extent {}; }
    if node.kind == Kind.Dot { return Extent { bytes: 4, breaks: (node.flags & DOT_ALL) != 0 }; }
    if node.kind == Kind.Class {
        let id = p.members[node.value].compiled;
        if id < 0 || p.sets[id].first == p.sets[id].past { return Extent {}; }
        return Extent { bytes: scalar_size(p.ranges[p.sets[id].past-1].high-1), breaks: class_contains(p, id, '\n') };
    }
    var bytes = scalar_size(node.value);
    if (node.flags & IGNORE_CASE) != 0 {
        var ch = next_fold(node.value);
        while ch != node.value { bytes = max(bytes, scalar_size(ch)); ch = next_fold(ch); }
    }
    Extent { bytes: bytes, breaks: node.value == '\n' }
}

recursive fn extent(p: const Program&, sequence: i64) -> Extent {
    var total = Extent {};
    var id = sequence;
    while id >= 0 {
        let node = p.nodes[id];
        var part = Extent {};
        if node.kind == Kind.Group { part = extent(p, node.value); }
        else if node.kind == Kind.Repeat { part = repeated_extent(extent(p, node.value), node.high); }
        else if node.kind == Kind.Choice { part = choice_extent(p, node); }
        else { part = atom_extent(p, node); }
        total = joined(total, part);
        id = node.next;
    }
    total
}

recursive fn choice_extent(p: const Program&, node: Node) -> Extent {
    var total = Extent {};
    var arm = node.value;
    while arm >= 0 {
        let part = extent(p, p.nodes[arm].value);
        total.bytes = if total.bytes < 0 || part.bytes < 0 { -1 } else { max(total.bytes, part.bytes) };
        total.breaks = total.breaks || part.breaks;
        arm = p.nodes[arm].next;
    }
    total
}

// Bytes from common to rare in code and prose. The rest is rarer still.
const COMMON_BYTES: const u8[:] = " etaonirsl\ncdu_mpf,(.)hgyb=\"v;:-wx/01k2{}'&*#>3<[]j45TSE6A8C79RI$qNLOPDMFzB";

fn rarity(byte: u8) -> i64 {
    let at = position(COMMON_BYTES, byte);
    if at < 0 { COMMON_BYTES.len } else { at }
}

root struct Stretches {
    current: Needle = Needle {},
    passed: Extent = Extent {},
    // The expression is a single literal.
    exact: bool = true,
    visits: i64 = 0,
    nodes: i64[>..<] = [],
}

// Append a literal. A letter in any case gets its lower case and a bit that
// folds the text. Other scalars with two cases have no fixed bytes, and
// neither do k and s, which also match the Kelvin sign and the long s.
fn add_literal(p: Program&, node: Node) -> bool {
    let ch = node.value;
    let byte = (node.flags & BYTE_MATCH) != 0;
    var folds = (node.flags & IGNORE_CASE) != 0;
    if ch > 127 && (byte || (folds && next_fold(ch) != ch)) { return false; }
    folds = folds && ch < 128 && hx::char_is_alphabetic(ch);
    if folds && (node.flags & ASCII) == 0 && ((ch|32) == 'k' || (ch|32) == 's') { return false; }
    push_utf8(p.literal, if folds { ch|32 } else { ch });
    p.literal_folds.resize(p.literal.len, if folds { 32 } else { 0 });
    true
}

const MAX_NEEDLES = 3;

// A longer text with rarer bytes stops the search less often. It is best at
// the start, and almost useless if nothing limits the distance to the start.
fn finish_stretch(p: Program&, s: Stretches&) {
    var needle = s.current;
    needle.past = p.literal.len;
    s.current = Needle { first: p.literal.len, past: p.literal.len, before: s.passed, .. };
    if needle.past == needle.first { return; }
    for byte in p.literal[needle.first..min(needle.past, needle.first+8)] { needle.worth += 16+rarity(byte); }
    if needle.before.bytes < 0 && needle.before.breaks { needle.worth = 1; }
    else if needle.before.bytes == 0 { needle.worth += 64; }
    p.needles.push(needle);
    var at = p.needles.len-1;
    while at > 0 && p.needles[at-1].worth < needle.worth { p.needles[at] = p.needles[at-1]; at -= 1; }
    p.needles[at] = needle;
    if p.needles.len > MAX_NEEDLES { p.needles.pop_n(1); }
}

fn pass(p: Program&, s: Stretches&, part: Extent) {
    s.passed = joined(s.passed, part);
    s.exact = false;
    finish_stretch(p, s);
}

recursive fn collect_stretches(p: Program&, s: Stretches&, sequence: i64) {
    let base = s.nodes.len;
    var id = sequence;
    while id >= 0 { s.nodes.push(id); id = p.nodes[id].next; }
    while s.nodes.len > base {
        let node = p.nodes[s.nodes.pop()];
        s.visits += 1;
        match node.kind {
            Literal => {
                if add_literal(p, node) { s.passed = joined(s.passed, atom_extent(p, node)); }
                else { pass(p, s, atom_extent(p, node)); }
            },
            Look => { s.exact = false; },
            Group => { collect_stretches(p, s, node.value); },
            Repeat => {
                let one = extent(p, node.value);
                if node.low == 0 { pass(p, s, repeated_extent(one, node.high)); }
                else {
                    // Nested repetitions multiply, so write out only a few.
                    let times = if s.visits < 256 { min(node.low, 8) } else { 1 };
                    for _ in times { collect_stretches(p, s, node.value); }
                    if times < node.high || node.high < 0 {
                        pass(p, s, repeated_extent(one, if node.high < 0 { -1 } else { node.high-times }));
                    }
                }
            },
            Choice => { pass(p, s, choice_extent(p, node)); },
            _ => { pass(p, s, atom_extent(p, node)); }
        }
    }
}

// Find the texts that are the most useful to look for.
fn literal_plan(p: Program&, expression: i64) {
    var s = Stretches {};
    collect_stretches(p, s, expression);
    finish_stretch(p, s);
    p.exact = s.exact && p.needles.len > 0;
    // A byte that is everywhere stops the search more often than it helps.
    if !p.exact { p.needles.retain() { it.past > it.first+1 || rarity(p.literal[it.first]) >= 10 }; }
    for &needle in p.needles {
        needle.probe = make_probe(p.literal[needle.first..needle.past], p.literal_folds[needle.first..needle.past]);
    }
}

const MEASURED = 1024*1024;
const SAMPLES = 4;
const SAMPLE = 4096;
// Bytes of a needle that are compared as probes.
const TRIED = 12;

fn bytes_like(counts: const i32[256]&, byte: u8, fold: u8) -> i64 {
    if fold == 0 { counts[byte] } else { counts[byte]+counts[byte & ~fold] }
}

// Look at some of a long text for the needle and the probes in it that
// occur the least.
fn measure_needles(p: const Program&, text: const u8[:], chosen: Needle&) {
    var counts: i32[256] = [0;256];
    for k in SAMPLES { for byte in text[k*(text.len/SAMPLES)..][..SAMPLE] { counts[byte]++; } }
    var least = 0x7fffffff;
    for needle in p.needles {
        let literal = p.literal[needle.first..needle.past];
        let folds = p.literal_folds[needle.first..needle.past];
        let a, b, sightings = measure_probes(literal, folds, text, counts);
        // From a needle that is far from the start the way back is longer.
        var cost = sightings;
        if needle.before.bytes < 0 { cost *= if needle.before.breaks { 64 } else { 2 }; }
        if cost >= least { continue; }
        least = cost;
        chosen = needle;
        chosen.probe = make_probe(literal, folds, a, b);
    }
}

// The best two probes, and how often they occur together in the samples.
// One is enough if it is rare.
fn measure_probes(literal: const u8[:], folds: const u8[:], text: const u8[:], counts: const i32[256]&) -> i64, i64, i64 {
    const RARE = 8;
    var order: i64[>..] = [];
    for i in min(literal.len, 64) { order.push(i); }
    sort(order) { a, b => bytes_like(counts, literal[a], folds[a]) < bytes_like(counts, literal[b], folds[b]) };
    let rare = order[..min(order.len, TRIED)];
    let a = rare[0];
    let alone = bytes_like(counts, literal[a], folds[a]);
    if alone <= RARE || rare.len == 1 { return a, a, alone; }
    var together: i64[TRIED] = [0;TRIED];
    for k in SAMPLES {
        let first = k*(text.len/SAMPLES);
        for at in first..min(first+SAMPLE, text.len-64) {
            if (text[at+a] | folds[a]) != literal[a] { continue; }
            for i in 1..rare.len { if (text[at+rare[i]] | folds[rare[i]]) == literal[rare[i]] { together[i] += 1; } }
        }
    }
    var best = 1;
    for i in 2..rare.len { if together[i] < together[best] { best = i; } }
    return a, rare[best], together[best];
}

inline fn repeated(byte: u8) -> u64 { (byte as u64) * 0x0101010101010101 }

// Without a text to measure, go by how common the bytes usually are.
fn make_probe(text: const u8[:], folds: const u8[:]) -> Probe {
    let literal = text[..min(text.len, 64)];
    var a = 0;
    for byte, i in literal { if rarity(byte) > rarity(literal[a]) { a = i; } }
    var b = if a == 0 { literal.len-1 } else { 0 };
    for byte, i in literal { if i != a && rarity(byte) > rarity(literal[b]) { b = i; } }
    make_probe(text, folds, a, b)
}

fn make_probe(literal: const u8[:], folds: const u8[:], a: i64, b: i64) -> Probe {
    var probe = Probe {
        a: a, first: repeated(literal[a]), first_fold: repeated(folds[a]),
        b: b, second: repeated(literal[b]), second_fold: repeated(folds[b]), ..
    };
    for i in min(literal.len, 8) {
        let lane: u64 = (255 as u64) << (8*i);
        probe.head |= repeated(literal[i]) & lane;
        probe.head_fold |= repeated(folds[i]) & lane;
        probe.head_mask |= lane;
    }
    probe
}

fn literal_at(p: const Program&, needle: const Needle&, text: const u8[:], at: i64) -> bool {
    let size = needle.past-needle.first;
    let probe .= needle.probe;
    if at+max(size, 8) <= text.len {
        if ((binary::u64le(text, at) | probe.head_fold) ^ probe.head) & probe.head_mask != 0 { return false; }
        if size <= 8 { return true; }
    }
    for i in size { if (text[at+i] | p.literal_folds[needle.first+i]) != p.literal[needle.first+i] { return false; } }
    true
}

// Bytes that differ from a probe have a bit in the result.
inline fn first_word(text: const u8[:], at: i64, q: const Probe&) -> u64 {
    (binary::u64le(text, at+q.a) | q.first_fold) ^ q.first
}

inline fn both_words(text: const u8[:], at: i64, q: const Probe&) -> u64 {
    first_word(text, at, q) | ((binary::u64le(text, at+q.b) | q.second_fold) ^ q.second)
}

const STRIDE = 32;

// True if no byte of four words is zero.
inline fn none_zero(x: u64, y: u64, z: u64, w: u64) -> bool {
    const LOW: u64 = 0x7f7f7f7f7f7f7f7f;
    // A zero byte in any word leaves a gap.
    (((x & LOW)+LOW) | x) & (((y & LOW)+LOW) | y) & (((z & LOW)+LOW) | z) & (((w & LOW)+LOW) | w) | LOW ==
        0xffffffffffffffff
}

// The start of the 32 bytes that may have a probe, or a place after LAST-24.
fn skip_words(text: const u8[:], start: i64, last: i64, q: const Probe&) -> i64 {
    var at = start;
    let a, b = q.a, q.b;
    let first, first_fold = q.first, q.first_fold;
    let second, second_fold = q.second, q.second_fold;
    if a == b {
        while at+24 <= last {
            let s = text[at+a..][..STRIDE];
            if !none_zero((binary::u64le(s, 0) | first_fold) ^ first, (binary::u64le(s, 8) | first_fold) ^ first,
                          (binary::u64le(s, 16) | first_fold) ^ first, (binary::u64le(s, 24) | first_fold) ^ first) { return at; }
            at += STRIDE;
        }
        return at;
    }
    while at+24 <= last {
        let s = text[at+a..][..STRIDE];
        let t = text[at+b..][..STRIDE];
        if !none_zero(((binary::u64le(s, 0) | first_fold) ^ first) | ((binary::u64le(t, 0) | second_fold) ^ second),
                      ((binary::u64le(s, 8) | first_fold) ^ first) | ((binary::u64le(t, 8) | second_fold) ^ second),
                      ((binary::u64le(s, 16) | first_fold) ^ first) | ((binary::u64le(t, 16) | second_fold) ^ second),
                      ((binary::u64le(s, 24) | first_fold) ^ first) | ((binary::u64le(t, 24) | second_fold) ^ second)) { return at; }
        at += STRIDE;
    }
    at
}

// The first place of the needle before PAST, or PAST. The text must
// contain the whole needle at every place before that.
fn find_literal(p: const Program&, needle: const Needle&, text: const u8[:], start: i64, past: i64) -> i64 {
    let q = needle.probe;
    let last = min(past, text.len-max(q.a, q.b))-8;
    var at = start;
    while at <= last {
        at = skip_words(text, at, last, q);
        for _ in 4 {
            if at > last { break; }
            var hits = lanes::zero(both_words(text, at, q));
            while hits != 0 {
                let found = at+ctz(hits)/8;
                if literal_at(p, needle, text, found) { return found; }
                hits &= hits-1;
            }
            at += 8;
        }
    }
    while at < past && !literal_at(p, needle, text, at) { at += 1; }
    at
}
