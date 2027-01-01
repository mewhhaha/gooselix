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
    Extent { bytes:if a.bytes < 0 || b.bytes < 0 { -1 } else { a.bytes+b.bytes }, breaks:a.breaks || b.breaks }
}

fn repeated_extent(one: Extent, times: i64) -> Extent {
    if times == 0 { return Extent {}; }
    let bytes = if one.bytes == 0 { 0 } else if one.bytes < 0 || times < 0 || times > 65536 { -1 } else { one.bytes*times };
    Extent { bytes:bytes, breaks:one.breaks }
}

fn atom_extent(p: const Program&, node: Node) -> Extent {
    if node.kind == Kind.Look { return Extent {}; }
    if node.kind == Kind.Dot { return Extent { bytes:4, breaks:(node.flags & DOT_ALL) != 0 }; }
    if node.kind == Kind.Class {
        let id = p.members[node.value].compiled;
        if id < 0 || p.sets[id].first == p.sets[id].past { return Extent {}; }
        return Extent { bytes:scalar_size(p.ranges[p.sets[id].past-1].high-1), breaks:class_contains(p,id,'\n') };
    }
    var bytes = scalar_size(node.value);
    if (node.flags & IGNORE_CASE) != 0 {
        var ch = next_fold(node.value);
        while ch != node.value { bytes = max(bytes,scalar_size(ch)); ch = next_fold(ch); }
    }
    Extent { bytes:bytes, breaks:node.value == '\n' }
}

recursive fn extent(p: const Program&, sequence: i64) -> Extent {
    var total = Extent {};
    var id = sequence;
    while id >= 0 {
        let node = p.nodes[id];
        var part = Extent {};
        if node.kind == Kind.Group { part = extent(p,node.value); }
        else if node.kind == Kind.Repeat { part = repeated_extent(extent(p,node.value),node.high); }
        else if node.kind == Kind.Choice { part = choice_extent(p,node); }
        else { part = atom_extent(p,node); }
        total = joined(total,part);
        id = node.next;
    }
    total
}

recursive fn choice_extent(p: const Program&, node: Node) -> Extent {
    var total = Extent {};
    var arm = node.value;
    while arm >= 0 {
        let part = extent(p,p.nodes[arm].value);
        total.bytes = if total.bytes < 0 || part.bytes < 0 { -1 } else { max(total.bytes,part.bytes) };
        total.breaks = total.breaks || part.breaks;
        arm = p.nodes[arm].next;
    }
    total
}

// Bytes from common to rare in code and prose. The rest is rarer still.
const COMMON_BYTES: const u8[:] = " etaonirsl\ncdu_mpf,(.)hgyb=\"v;:-wx/01k2{}'&*#>3<[]j45TSE6A8C79RI$qNLOPDMFzB";

fn rarity(byte: u8) -> i64 {
    let at = position(COMMON_BYTES,byte);
    if at < 0 { COMMON_BYTES.len } else { at }
}

// A stretch of the expression that only matches one text, and what can come
// before it in a match.
struct Stretch { first: i64 = 0, past: i64 = 0, before: Extent = Extent {} }

root struct Stretches {
    current: Stretch = Stretch {},
    best: Stretch = Stretch {},
    worth: i64 = 0,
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
    push_utf8(p.literal,if folds { ch|32 } else { ch });
    p.literal_folds.resize(p.literal.len,if folds { 32 } else { 0 });
    true
}

// A longer text with rarer bytes stops the search less often. It is best at
// the start, and almost useless if nothing limits the distance to the start.
fn finish_stretch(p: const Program&, s: Stretches&) {
    s.current.past = p.literal.len;
    var worth = 0;
    for byte in p.literal[s.current.first..min(s.current.past,s.current.first+8)] { worth += 16+rarity(byte); }
    if worth > 0 {
        let before = s.current.before;
        if before.bytes < 0 && before.breaks { worth = 1; }
        else if before.bytes == 0 { worth += 64; }
    }
    if worth > s.worth { s.best = s.current; s.worth = worth; }
    s.current = Stretch { first:p.literal.len, past:p.literal.len, before:s.passed };
}

fn pass(p: const Program&, s: Stretches&, part: Extent) {
    s.passed = joined(s.passed,part);
    s.exact = false;
    finish_stretch(p,s);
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
                if add_literal(p,node) { s.passed = joined(s.passed,atom_extent(p,node)); }
                else { pass(p,s,atom_extent(p,node)); }
            },
            Look => { s.exact = false; },
            Group => { collect_stretches(p,s,node.value); },
            Repeat => {
                let one = extent(p,node.value);
                if node.low == 0 { pass(p,s,repeated_extent(one,node.high)); }
                else {
                    // Nested repetitions multiply, so write out only a few.
                    let times = if s.visits < 256 { min(node.low,8) } else { 1 };
                    for _ in times { collect_stretches(p,s,node.value); }
                    if times < node.high || node.high < 0 {
                        pass(p,s,repeated_extent(one,if node.high < 0 { -1 } else { node.high-times }));
                    }
                }
            },
            Choice => { pass(p,s,choice_extent(p,node)); },
            _ => { pass(p,s,atom_extent(p,node)); }
        }
    }
}

// Keep the most useful text of the expression in p.literal.
fn literal_plan(p: Program&, expression: i64) {
    var s = Stretches {};
    collect_stretches(p,s,expression);
    finish_stretch(p,s);
    var size = s.best.past-s.best.first;
    // A byte that is everywhere stops the search more often than it helps.
    if size == 1 && !s.exact && rarity(p.literal[s.best.first]) < 10 { size = 0; }
    if s.best.first > 0 {
        p.literal[..size].move_from(p.literal[s.best.first..s.best.first+size]);
        p.literal_folds[..size].move_from(p.literal_folds[s.best.first..s.best.first+size]);
    }
    p.literal.pop_n(p.literal.len-size);
    p.literal_folds.pop_n(p.literal_folds.len-size);
    p.before = s.best.before;
    p.exact = s.exact && size > 0;
    if size > 0 { p.probe = make_probe(p.literal,p.literal_folds); }
}

inline fn repeated(byte: u8) -> u64 { (byte as u64) * 0x0101010101010101 }

fn make_probe(text: const u8[:], folds: const u8[:]) -> Probe {
    let literal = text[..min(text.len,64)];
    var a = 0;
    for byte,i in literal { if rarity(byte) > rarity(literal[a]) { a = i; } }
    var b = if a == 0 { literal.len-1 } else { 0 };
    for byte,i in literal { if i != a && rarity(byte) > rarity(literal[b]) { b = i; } }
    var probe = Probe {
        a:a, first:repeated(literal[a]), first_fold:repeated(folds[a]),
        b:b, second:repeated(literal[b]), second_fold:repeated(folds[b]), ..
    };
    for i in min(literal.len,8) {
        let lane: u64 = (255 as u64) << (8*i);
        probe.head |= repeated(literal[i]) & lane;
        probe.head_fold |= repeated(folds[i]) & lane;
        probe.head_mask |= lane;
    }
    probe
}

fn literal_at(p: const Program&, text: const u8[:], at: i64) -> bool {
    let size = p.literal.len;
    if at+max(size,8) <= text.len {
        if ((binary::u64le(text,at) | p.probe.head_fold) ^ p.probe.head) & p.probe.head_mask != 0 { return false; }
        if size <= 8 { return true; }
    }
    for byte,i in p.literal { if (text[at+i] | p.literal_folds[i]) != byte { return false; } }
    true
}

// Bytes that differ from both probes have a bit in the result.
inline fn probe_word(text: const u8[:], at: i64, q: const Probe&) -> u64 {
    ((binary::u64le(text,at+q.a) | q.first_fold) ^ q.first) | ((binary::u64le(text,at+q.b) | q.second_fold) ^ q.second)
}

// The first place of the literal before PAST, or PAST. The text must
// contain the whole literal at every place before that.
fn find_literal(p: const Program&, text: const u8[:], start: i64, past: i64) -> i64 {
    const LOW: u64 = 0x7f7f7f7f7f7f7f7f;
    let q = p.probe;
    let last = min(past,text.len-max(q.a,q.b))-8;
    var at = start;
    while at <= last {
        let x = probe_word(text,at,q);
        // A zero byte in any word leaves a gap. Most text has none.
        if at+24 <= last {
            let y = probe_word(text,at+8,q);
            let z = probe_word(text,at+16,q);
            let w = probe_word(text,at+24,q);
            if ((((x & LOW)+LOW) | x) & (((y & LOW)+LOW) | y) & (((z & LOW)+LOW) | z) & (((w & LOW)+LOW) | w) | LOW) ==
               0xffffffffffffffff { at += 32; continue; }
        }
        var hits = lanes::zero(x);
        while hits != 0 {
            let found = at+ctz(hits)/8;
            if literal_at(p,text,found) { return found; }
            hits &= hits-1;
        }
        at += 8;
    }
    while at < past && !literal_at(p,text,at) { at += 1; }
    at
}
