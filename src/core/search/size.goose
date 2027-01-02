// NFA size accounting for helix-stdx/src/rope.rs. The editor uses
// regex-automata's forward and reverse Thompson compilers. Gooselix
// evaluates Unicode code points directly, so derive the equivalent
// byte-state costs separately. See LICENSE.regex.
namespace hxre;

import std;
import core.search.classes;
import core.search.hir;
import core.search.program;

// regex-automata's two Thompson builders have separate 10 MiB limits.
// A forward sparse state costs 32 bytes plus 8 per transition. Reverse
// Unicode classes use a union, an exit and a byte state per shared UTF-8
// prefix. Simple-fold classes have at most four scalar members.
inline fn scalar_size(ch: i64) -> i64 {
    if ch < 128 { return 1; }
    if ch < 2048 { return 2; }
    if ch < 65536 { return 3; }
    return 4;
}

fn leading_byte(ch: i64) -> i64 {
    if ch < 128 { return ch; }
    if ch < 2048 { return 0xC0 | (ch >> 6); }
    if ch < 65536 { return 0xE0 | (ch >> 12); }
    return 0xF0 | (ch >> 18);
}

// Split an inclusive scalar range at UTF-8 length changes, the surrogate
// gap, and partially covered continuation-byte blocks. Each resulting
// sequence is a Cartesian product of byte ranges (regex-syntax/src/utf8.rs).
fn sequence_end(start: i64, last: i64) -> i64 {
    if start < 128 { return min(last, 127); }
    var stop = last;
    if start < 0x800 { stop = min(stop, 0x7ff); }
    else if start < 0xd800 { stop = min(stop, 0xd7ff); }
    else if start < 0x10000 { stop = min(stop, 0xffff); }
    for n in 1..4 {
        let mask = (1 << (6*n))-1;
        if (start & ~mask) == (stop & ~mask) { break; }
        if (start & mask) != 0 { return start | mask; }
        if (stop & mask) != mask { stop = (stop & ~mask)-1; }
    }
    return stop;
}

struct Suffix { key: i64 = -1, id: i64 = 0 }

// Reverse UTF-8 compilation shares suffixes within a class. A collision
// replaces the previous entry in a 1,000-slot FNV-1a cache. State IDs
// increase across classes, so an earlier class can never supply a hit.
fn byte_state(cache: Suffix[>..]&, states: i64&, from: i64, a: i64, b: i64) -> i64 {
    var hash: u64 = 14695981039346656037;
    hash = (hash ^ (from as u64))*1099511628211;
    hash = (hash ^ (a as u64))*1099511628211;
    hash = (hash ^ (b as u64))*1099511628211;
    let slot = (hash%1000) as i64;
    let key = (from << 16) | (a << 8) | b;
    if cache[slot].key == key { return cache[slot].id; }
    let id: i64 = states;
    states += 1;
    cache[slot] = Suffix { key:key, id:id };
    return id;
}

fn unicode_cost(cache: Suffix[>..]&, spans: const Interval[:], base: i64) -> i64, i64 {
    let sink = base+1;
    var states = base+2;
    var sequences = 0;
    for span in spans {
        var a = span.low;
        while a < span.high {
            if a >= 0xd800 && a < 0xe000 { a = 0xe000; continue; }
            let b = sequence_end(a, span.high-1);
            var id = byte_state(cache, states, sink, leading_byte(a), leading_byte(b));
            var shift = (scalar_size(a)-2)*6;
            while shift >= 0 {
                let x = 128 | ((a>>shift)&63);
                let y = 128 | ((b>>shift)&63);
                id = byte_state(cache, states, id, x, y);
                shift -= 6;
            }
            sequences += 1;
            a = b+1;
        }
    }
    return states-base, 4*sequences;
}

// The forward UTF-8 builder shares suffixes of its byte trie. Sorted
// scalar intervals leave at most one unfinished node at each of four
// depths. Each node has at most 256 disjoint byte ranges. Keys are packed
// as destination-state, first byte, last byte.
struct Sparse { id: i64 = -1, first: i64 = 0, past: i64 = 0 }

root struct ForwardBuilder {
    target: i64 = 0,
    depth: i64 = 0,
    path: i64[4] = [0;4],
    lengths: i64[4] = [0;4],
    pending: i64[1024] = [0;1024],
    states: Sparse[>..] = [],
    keys: i64[>..] = [],
}

fn freeze_suffix(f: ForwardBuilder&, common: i64, states: i64&, extra: i64&) {
    var target = f.target;
    var depth = f.depth;
    while depth > common {
        depth -= 1;
        let first = depth*256;
        f.pending[first+f.lengths[depth]] = (target << 16) | f.path[depth];
        f.lengths[depth] += 1;
        if depth == common { break; }
        let past = first+f.lengths[depth];
        f.lengths[depth] = 0;
        var hash: u64 = 14695981039346656037;
        for key in f.pending[first..past] {
            hash = (hash ^ (((key>>8)&255) as u64))*1099511628211;
            hash = (hash ^ ((key&255) as u64))*1099511628211;
            hash = (hash ^ ((key>>16) as u64))*1099511628211;
        }
        let slot = (hash%10000) as i64;
        let found = f.states[slot];
        if found.id > f.target && f.keys[found.first..found.past] == f.pending[first..past] {
            target = found.id;
            continue;
        }
        target = states;
        states += 1;
        extra += (past-first)*8;
        let start = f.keys.len;
        f.keys.append(f.pending[first..past]);
        f.states[slot] = Sparse { id:target, first:start, past:f.keys.len };
    }
}

fn forward_unicode(f: ForwardBuilder&, spans: const Interval[:], states: i64&, extra: i64&) {
    if f.states.len == 0 { f.states.resize(10000, Sparse {}); }
    f.target = states;
    states += 1;
    f.keys.clear();
    f.depth = 0;
    for span in spans {
        var a = span.low;
        while a < span.high {
            if a >= 0xd800 && a < 0xe000 { a = 0xe000; continue; }
            let b = sequence_end(a, span.high-1);
            let width = scalar_size(a);
            var path = [0;4];
            path[0] = (leading_byte(a)<<8) | leading_byte(b);
            for i in 1..width {
                let shift = 6*(width-i-1);
                path[i] = 0x8080 | (((a>>shift)&63)<<8) | ((b>>shift)&63);
            }
            var common = 0;
            while common < f.depth && common < width && path[common] == f.path[common] { common += 1; }
            freeze_suffix(f, common, states, extra);
            f.depth = width;
            f.path = path;
            a = b+1;
        }
    }
    freeze_suffix(f, 0, states, extra);
    // The root has no parent and cannot be shared with a child node.
    states += 1;
    extra += f.lengths[0]*8;
    f.lengths[0] = 0;
}

// Literal alternatives share a trie. A state splits into chunks where a
// shorter literal ends, so that a longer one listed later cannot win.
struct TrieState { chunks: i64 = 0, filled: i64 = 0, size: i64 = 0, active: i64 = 0, extra: i64 = 0 }
struct TrieEdge { chunk: i64, target: i64 }

fn close_chunk(state: TrieState&) {
    if state.active > 0 { state.filled += 1; }
    if state.active > 1 { state.extra += 8*state.active; }
    state.active = 0;
}

fn trie_cost(h: const Simplifier&, arms: const i64[:], reverse: bool) -> i64, i64 {
    var states: TrieState[>..] = [TrieState {}];
    var edges = dictionary<i64, TrieEdge> {};
    for arm in arms {
        let term = h.terms[arm];
        var at = 0;
        for i in term.past-term.first {
            let byte: i64 = h.bytes[if reverse { term.past-1-i } else { term.first+i }];
            let next = TrieEdge { chunk:states[at].chunks, target:states.len };
            let key = (at << 8) | byte;
            var edge: TrieEdge = edges.get_or_insert(key, next);
            if edge.chunk != next.chunk {
                edge = next;
                let _ = edges.insert(key, next);
            }
            if edge.target == states.len {
                states[at].size += 1;
                states[at].active += 1;
                states.push(TrieState {});
            }
            at = edge.target;
        }
        if states[at].size > 0 || states[at].chunks == 0 {
            close_chunk(states[at]);
            states[at].chunks += 1;
        }
    }
    // Leaves all transition to one shared empty state.
    var count = 1;
    var extra = 0;
    for &state in states {
        if state.size == 0 { continue; }
        close_chunk(state);
        count += state.filled+1;
        extra += state.extra+4*(state.filled+state.chunks);
    }
    return count, extra;
}

// regex-automata/src/nfa/thompson/compiler.rs, without the automaton.
// A state takes 32 bytes, plus 8 per range or 4 per alternate. The end of
// a term always gains one transition. It only adds an alternate if the
// term ends in the split of an unbounded repetition.
root struct Automaton {
    limit: i64,
    reverse: bool,
    states: i64 = 0,
    extra: i64 = 0,
    cache: Suffix[>..] = [],
}

fn overflows(n: const Automaton&) -> bool { n.states*32+n.extra > n.limit }

fn class_cost(p: const Program&, n: Automaton&, f: ForwardBuilder&, term: Hir) {
    let spans = p.ranges[term.first..term.past];
    if !term.variable {
        n.states += 2;
        n.extra += 8*spans.len;
    } else if n.reverse {
        if n.cache.len == 0 { n.cache.resize(1000, Suffix {}); }
        let count, edges = unicode_cost(n.cache, spans, n.states);
        n.states += count;
        n.extra += edges;
    } else { forward_unicode(f, spans, n.states, n.extra); }
}

recursive fn repeat_cost(p: const Program&, h: Simplifier&, n: Automaton&, f: ForwardBuilder&, term: Hir) {
    let child = h.children[term.first];
    if term.high < 0 {
        n.extra += 8;
        if term.low == 0 {
            if h.terms[child].shortest > 0 {
                n.states += 1;
                term_cost(p, h, n, f, child);
                return;
            }
            // (x+)? keeps the right priority if x can match the empty string.
            term_cost(p, h, n, f, child);
            n.states += 3;
            n.extra += 8;
            return;
        }
        for _ in term.low { term_cost(p, h, n, f, child); if overflows(n) { return; } }
        n.states += 1;
        return;
    }
    if term.high == 1 {
        n.states += 1;
        n.extra += 8;
        term_cost(p, h, n, f, child);
        n.states += 1;
        return;
    }
    for _ in term.low { term_cost(p, h, n, f, child); if overflows(n) { return; } }
    if term.high == term.low { return; }
    // The required part is a state even without iterations.
    n.states += if term.low == 0 { 2 } else { 1 };
    for _ in term.low..term.high {
        n.states += 1;
        n.extra += 8;
        term_cost(p, h, n, f, child);
        if overflows(n) { return; }
    }
}

recursive fn alternation_cost(p: const Program&, h: Simplifier&, n: Automaton&, f: ForwardBuilder&, term: Hir) {
    var literals = true;
    for id in h.children[term.first..term.past] { literals = literals && h.terms[id].kind == Term.Literal; }
    if literals {
        let states, extra = trie_cost(h, h.children[term.first..term.past], n.reverse);
        n.states += states;
        n.extra += extra;
        return;
    }
    for i in term.first..term.past {
        term_cost(p, h, n, f, h.children[i]);
        if overflows(n) { return; }
        if i == term.first+1 { n.states += 2; }
        n.extra += 4;
    }
}

recursive fn term_cost(p: const Program&, h: Simplifier&, n: Automaton&, f: ForwardBuilder&, id: i64) {
    let side = if n.reverse { 1 } else { 0 };
    let term = h.terms[id];
    if term.states[side] >= 0 {
        n.states += term.states[side];
        n.extra += term.extra[side];
        return;
    }
    let states = n.states;
    let extra = n.extra;
    let size = term.past-term.first;
    if term.kind == Term.Literal { n.states += size; }
    else if term.kind == Term.Class { class_cost(p, n, f, term); }
    else if term.kind == Term.Repeat { repeat_cost(p, h, n, f, term); }
    else if term.kind == Term.Alternation { alternation_cost(p, h, n, f, term); }
    else if term.kind == Term.Capture {
        // Only the forward program records captures.
        let mark = if n.reverse { 0 } else { 1 };
        n.states += mark;
        term_cost(p, h, n, f, h.children[term.first]);
        n.states += mark;
    } else if term.kind == Term.Concat {
        for i in size {
            term_cost(p, h, n, f, h.children[if n.reverse { term.past-1-i } else { term.first+i }]);
            if overflows(n) { return; }
        }
    } else { n.states += 1; }
    if !term.variable && !overflows(n) {
        h.terms[id].states[side] = n.states-states;
        h.terms[id].extra[side] = n.extra-extra;
    }
}

fn direction_fits(p: const Program&, h: Simplifier&, root_term: i64, limit: i64, reverse: bool) -> bool {
    var n = Automaton { limit:limit, reverse:reverse, .. };
    var f = ForwardBuilder {};
    let term = h.terms[root_term];
    // An unanchored search first loops over any byte.
    if if reverse { term.at_end } else { term.at_start } { n.states += 1; }
    else { n.states += 3; n.extra += 16; }
    if !reverse { n.states += 1; }
    term_cost(p, h, n, f, root_term);
    // The match state, and the end of the whole match as a capture.
    n.states += if reverse { 1 } else { 2 };
    !overflows(n)
}

// An upper bound in units of 256 bytes. An assertion, a character or an
// iteration takes less than one unit and a dot less than five.
recursive fn weight(p: const Program&, head: i64) -> i64 {
    const TOO_LARGE = 1 << 30;
    var total = 1;
    var id = head;
    while id >= 0 && total < TOO_LARGE {
        let node = p.nodes[id];
        if node.kind == Kind.Group { total += 1+weight(p, node.value); }
        else if node.kind == Kind.Repeat {
            total += 1+max(1, max(node.low, node.high))*(1+weight(p, node.value));
        } else if node.kind == Kind.Choice {
            var arm = node.value;
            while arm >= 0 && total < TOO_LARGE {
                total += 1+weight(p, p.nodes[arm].value);
                arm = p.nodes[arm].next;
            }
        } else if node.kind == Kind.Class { total += 2048+16*p.members.len; }
        else { total += 5; }
        id = node.next;
    }
    min(total, TOO_LARGE)
}

// Both Thompson automata must stay within the limit. grep-regex allows
// ten times more in a workspace search.
fn pattern_fits(p: Program&, head: i64) -> bool {
    let limit = if p.workspace { NFA_LIMIT*10 } else { NFA_LIMIT };
    if weight(p, head)*256 <= limit-208 { return true; }
    var h = Simplifier {};
    let term = simplify(p, h, head);
    defer { p.ranges.clear(); }
    if p.error.len > 0 || p.ranges.len > MAX_RANGES { return false; }
    return direction_fits(p, h, term, limit, true) && direction_fits(p, h, term, limit, false);
}
