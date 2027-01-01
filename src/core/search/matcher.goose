// Prioritized NFA evaluation. At each UTF-8 scalar boundary the first
// thread reaching an instruction wins, keeping memory bounded by program
// size instead of exploring a backtracking tree. Every assertion sees the
// original document, including when a search is limited to one selection.
namespace hxre;

import std;
import os;
import binary;
import stdx.byte_lanes;
import core.chars;
import core.search.classes;
import core.search.compiler;
import core.search.program;

struct Thread { pc: i64, start: i64, trail: i64 = -1, until: i64 = -1 }
struct Capture { slot: i64, pos: i64, prev: i64 }
struct Hit { start: i64 = -1, end: i64 = -1, trail: i64 = -1 }
struct Iter {
    at: i64 = 0,
    last_end: i64 = -1,
    // A suspended scan owns the machine's live threads. Keep the public
    // match boundary intact while the internal scan head moves forward.
    resume: i64 = -1,
    best: Hit = Hit {},
    matched: i64 = 0,
    converted: i64 = 0,
    priority: i64 = -1,
    sliding: bool = false,
    // Large NFAs first locate the winning span, then replay only that
    // path's starting position to obtain capture offsets.
    capture_start: i64 = -1,
    capture_end: i64 = -1,
}

root struct Machine {
    queue: Thread[>..] = [],
    pending: Thread[>..] = [],
    seen: i64[>..] = [],
    epoch: i64 = 0,
    saved: Capture[>..] = [],
    compact: Capture[>..] = [],
    reclaim_at: i64 = 32768,
    slots: i64[>..] = [],
    starts: i64[>..] = [],
}

fn check_assertion(text: const u8[:], at: i64, predicate: i64, flags: i64) -> bool {
    if predicate == BEGIN_TEXT { return at == 0; }
    if predicate == END_TEXT { return at == text.len; }
    let left = hx::char_before(text[..at], at);
    let right = hx::char_at(text, at);
    if predicate == BEGIN_LINE {
        if at == 0 { return true; }
        if (flags & MULTILINE) == 0 { return false; }
        if (flags & CRLF) != 0 && left == '\r' { return right != '\n'; }
        return left == '\n';
    }
    if predicate == END_LINE {
        if at == text.len { return true; }
        if (flags & MULTILINE) == 0 { return false; }
        if (flags & CRLF) != 0 { return right == '\r' || (right == '\n' && left != '\r'); }
        return right == '\n';
    }
    // A byte expression can stop inside a scalar. A missing UTF-8
    // character is not a word character, but Unicode negative and
    // half-boundaries also require valid bytes on the tested side.
    if (flags & ASCII) == 0 {
        if (predicate == NOT_BOUNDARY || predicate == BEGIN_HALF) &&
                left == 0xfffd && hx::prev_char(text[..at],at)+1 == at { return false; }
        if (predicate == NOT_BOUNDARY || predicate == END_HALF) &&
                right == 0xfffd && hx::next_char(text,at) == at+1 { return false; }
    }
    let a = word_char(left, (flags & ASCII) != 0);
    let b = word_char(right, (flags & ASCII) != 0);
    if predicate == BOUNDARY { return a != b; }
    if predicate == NOT_BOUNDARY { return a == b; }
    if predicate == BEGIN_WORD { return !a && b; }
    if predicate == END_WORD { return a && !b; }
    if predicate == BEGIN_HALF { return !a; }
    if predicate == END_HALF { return !b; }
    return false;
}

fn consumes(p: const Program&, op: Op, ch: i64) -> bool {
    if op.kind == Kind.Literal { return op.value == fold(ch,op.flags); }
    if op.kind == Kind.Dot {
        return (op.flags & DOT_ALL) != 0 || (ch != '\n' && ((op.flags & CRLF) == 0 || ch != '\r'));
    }
    if op.kind == Kind.Class { return class_contains(p,op.value,ch); }
    return false;
}

// Traverse epsilon transitions in priority order. Delaying the second arm
// of each split on a stack avoids recursion for deep or nullable repeats.
fn enqueue(p: const Program&, m: Machine&, text: const u8[:], at: i64,
           initial: Thread, capture: bool) {
    var thread = initial;
    while true {
        while m.seen[thread.pc] != m.epoch {
            m.seen[thread.pc] = m.epoch;
            let op = p.ops[thread.pc];
            if op.kind == Kind.Split {
                if m.seen[op.value] != m.epoch {
                    m.pending.push(Thread { pc: op.value, start: thread.start, trail: thread.trail, .. });
                }
            } else if op.kind == Kind.Look {
                if !check_assertion(text,at,op.value,op.flags) { break; }
            } else if op.kind == Kind.Save {
                if capture {
                    m.saved.push(Capture { slot: op.value, pos: at, prev: thread.trail });
                    thread.trail = m.saved.len - 1;
                }
            } else {
                m.queue.push(thread);
                break;
            }
            thread.pc = op.next;
        }
        if m.pending.len == 0 { break; }
        thread = m.pending.pop();
    }
}

fn capture_slots(m: Machine&, trail: i64, count: i64) {
    m.slots.clear();
    m.slots.resize(count * 2, -1);
    var index = trail;
    while index >= 0 {
        let c = m.saved[index];
        if m.slots[c.slot] < 0 { m.slots[c.slot] = c.pos; }
        index = c.prev;
    }
}

fn compact_one(m: Machine&, trail: i64, count: i64) -> i64 {
    capture_slots(m,trail,count);
    var next = -1;
    for value, slot in m.slots {
        if value < 0 { continue; }
        m.compact.push(Capture { slot: slot, pos: value, prev: next });
        next = m.compact.len - 1;
    }
    return next;
}

// Mark each shared trail only once. Capture slots begin at two, so a
// negative slot is an unambiguous visited bit during compaction.
fn mark_trail(m: Machine&, trail: i64) {
    var at = trail;
    while at >= 0 && m.saved[at].slot > 0 {
        m.saved[at].slot = -m.saved[at].slot;
        at = m.saved[at].prev;
    }
}

// Many optional groups can reach a common suffix by different paths.
// Only the first arrival survives. Reclaim discarded paths before they
// accumulate, retaining the shared prefix once across all live threads.
fn reclaim_trails(m: Machine&, best: Hit&) {
    mark_trail(m,best.trail);
    for i in m.queue.len {
        let trail = m.queue[i].trail;
        mark_trail(m,trail);
    }
    m.compact.clear();
    for i in m.saved.len {
        let c = m.saved[i];
        if c.slot >= 0 { continue; }
        let prev = if c.prev < 0 { -1 } else { m.saved[c.prev].prev };
        m.saved[i].prev = m.compact.len;
        m.compact.push(Capture { slot:-c.slot,pos:c.pos,prev:prev });
    }
    if best.trail >= 0 { best.trail = m.saved[best.trail].prev; }
    for &thread in m.queue {
        if thread.trail >= 0 { thread.trail = m.saved[thread.trail].prev; }
    }
    m.saved.clear();
    m.saved.append(m.compact);
    m.reclaim_at = max(32768,m.saved.len*2);
}

// Drop superseded capture writes on long repeats. A capture history then
// costs at most two entries per group per live thread.
fn compact_captures(m: Machine&, best: Hit&, count: i64) {
    if m.saved.len <= 8192 { return; }
    if m.saved.len <= 4 * (m.queue.len + 1) * count {
        if m.saved.len >= m.reclaim_at { reclaim_trails(m,best); }
        return;
    }
    m.compact.clear();
    best.trail = compact_one(m,best.trail,count);
    for i in m.queue.len {
        let old = m.queue[i].trail;
        let fresh = compact_one(m,old,count);
        m.queue[i].trail = fresh;
    }
    m.saved.clear();
    m.saved.append(m.compact);
}

inline fn valid_boundaries(p: const Program&, text: const u8[:], start: i64, end: i64) -> bool {
    if (p.boundaries & 1) != 0 && !check_assertion(text,start,BOUNDARY,p.literal_flags) { return false; }
    if (p.boundaries & 2) != 0 && !check_assertion(text,end,BOUNDARY,p.literal_flags) { return false; }
    return true;
}

// Return limit when this quantum has no candidate. Always leave the
// final byte eligible when the next byte belongs to a later quantum.
fn skip_to_prefix(p: const Program&, text: const u8[:], start: i64, limit: i64) -> i64 {
    var at = start;
    let filter .= p.prefix_filter;
    if filter.count == 0 { return limit; }
    while at < limit {
        if !p.leading[text[at]] {
            if filter.count <= 2 {
                while at+8 <= limit {
                    let word = binary::u64le(text,at);
                    var hits = lanes::zero(word ^ filter.words[0]);
                    if filter.count == 2 { hits |= lanes::zero(word ^ filter.words[1]); }
                    if hits != 0 { at += ctz(hits)/8; break; }
                    at += 8;
                }
            }
            while at < limit && !p.leading[text[at]] { at += 1; }
        }
        if filter.following == ANY_BYTE || at+1 >= limit || (filter.following & ((1 as u64) << (text[at+1]&63))) != 0 { break; }
        at += 1;
    }
    at
}

fn skip_to_line(text: const u8[:], start: i64, limit: i64, crlf: bool) -> i64 {
    var at = start;
    while at+8 <= limit {
        let word = binary::u64le(text,at-1);
        var hits = lanes::zero(word ^ 0x0a0a0a0a0a0a0a0a);
        if crlf { hits |= lanes::zero(word ^ 0x0d0d0d0d0d0d0d0d); }
        if hits != 0 { return at + ctz(hits)/8; }
        at += 8;
    }
    while at < limit && text[at-1] != '\n' && (!crlf || text[at-1] != '\r') {
        at += 1;
    }
    at
}

// The ring stores original byte positions for the folded scalar window.
// A failed boundary still leaves a suffix usable by an overlapping match.
fn scan_symbols(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
                end: i64, deadline_ns: i64) -> Hit {
    var n = if it.resume < 0 { 0 } else { it.matched };
    var slot = if it.resume < 0 { 0 } else { it.converted };
    var at = if it.resume < 0 { it.at } else { it.resume };
    it.resume = -1;
    if m.starts.len < p.symbols.len { m.starts.resize(p.symbols.len,0); }
    var check = if deadline_ns > 0 { at+4096 } else { end+1 };
    while at < end {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.matched = n;
                it.converted = slot;
                return Hit { start:-2, .. };
            }
            check = at+4096;
        }
        if n == 0 {
            let limit = min(check,end);
            at = skip_to_prefix(p,text,at,limit);
            if at >= limit { continue; }
        }
        let ch,next = hx::decode_char(text,at);
        if next > end { break; }
        if text[at] >= 128 && next == at+1 { n = 0; at = next; continue; }
        m.starts[slot] = at;
        slot += 1;
        if slot == p.symbols.len { slot = 0; }
        at = next;
        let value = fold(ch,p.literal_flags);
        while n > 0 && value != p.symbols[n] { n = p.failures[n-1]; }
        if value == p.symbols[n] { n += 1; }
        if n == p.symbols.len {
            if valid_boundaries(p,text,m.starts[slot],at) {
                it.converted = slot;
                return Hit { start:m.starts[slot], end:at, .. };
            }
            n = p.failures[n-1];
        }
    }
    return Hit {};
}

// Only these two non-ASCII scalars fold to an ASCII byte.
inline fn folded_byte(text: const u8[:], at: i64, end: i64) -> u8,i64 {
    let b = text[at];
    if b == 0xC5 && at+1 < end && text[at+1] == 0xBF { return 's',at+2; }
    if b == 0xE2 && at+2 < end && text[at+1] == 0x84 && text[at+2] == 0xAA { return 'k',at+3; }
    return b,at+1;
}

inline fn folded_start(first: u8, special: bool) -> u64 {
    if special {
        if first == 's' { return 0xC5C5C5C5C5C5C5C5; }
        if first == 'k' { return 0xE2E2E2E2E2E2E2E2; }
    }
    return 0;
}

// On a line the first prefix can reach every suffix that a later
// prefix could reach. Keep the last complete suffix for a greedy loop,
// including overlaps. A lazy loop stops at the first one. In dot-all
// mode the entire search range is one line.
fn scan_wildcard(p: const Program&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    let plan = p.wildcard;
    let lines = (plan.flags & DOT_ALL) == 0;
    let crlf = (plan.flags & CRLF) != 0;
    let first = p.literal[plan.left];
    let needle = (first as u64) * 0x0101010101010101;
    let bits: u64 = if p.ascii_fold && first >= 'a' && first <= 'z' { 0x2020202020202020 } else { 0 };
    let alt = folded_start(first,p.extended_fold);
    var best = if it.resume < 0 { Hit {} } else { it.best };
    var n = if it.resume < 0 { 0 } else { it.matched };
    var remaining = if it.resume < 0 { 0 } else { it.priority };
    var i = if it.resume < 0 { it.at } else { it.resume };
    it.resume = -1;
    var check = if deadline_ns > 0 { i+4096 } else { end+1 };
    while i < end {
        if i >= check {
            if clock_ns() >= deadline_ns {
                it.resume = i;
                it.matched = n;
                it.best = best;
                it.priority = remaining;
                return Hit { start:-2, .. };
            }
            check = i+4096;
        }
        let right = best.start >= 0;
        let base = if right { plan.left } else { 0 };
        let size = if right { p.literal.len-plan.left } else { plan.left };
        if n == 0 && !right {
            i = skip_to_prefix(p,text,i,min(end,check));
            if i >= end || i >= check { continue; }
        } else if n == 0 && remaining == 0 && i+8 <= end {
            let word = binary::u64le(text,i);
            var candidates = lanes::zero((word | bits) ^ needle);
            if alt != 0 { candidates |= lanes::zero(word ^ alt); }
            if lines {
                candidates |= lanes::zero(word ^ 0x0A0A0A0A0A0A0A0A);
                if crlf { candidates |= lanes::zero(word ^ 0x0D0D0D0D0D0D0D0D); }
            }
            if candidates == 0 { i += 8; continue; }
            i += ctz(candidates) / 8;
        }
        var b = text[i];
        if right && lines && (b == '\n' || (crlf && b == '\r')) {
            if best.end >= 0 { return best; }
            best = Hit {};
            remaining = 0;
            n = 0;
            i += 1;
            continue;
        }
        if remaining > 0 {
            i = hx::next_char(text,i);
            remaining -= 1;
            continue;
        }
        if p.extended_fold && b >= 128 { b,i = folded_byte(text,i,end); }
        else { i += 1; }
        if p.ascii_fold && b >= 'A' && b <= 'Z' { b += 32; }
        while n > 0 && b != p.literal[base+n] { n = p.failures[base+n-1]; }
        if b == p.literal[base+n] { n += 1; }
        if n != size { continue; }
        if right {
            best.end = i;
            if !plan.greedy { return best; }
            n = p.failures[base+n-1];
        } else {
            best.start = i-plan.left;
            if p.extended_fold {
                best.start = i;
                for _ in plan.left { best.start = hx::prev_char(text,best.start); }
            }
            remaining = plan.minimum;
            n = 0;
        }
    }
    if best.end >= 0 { return best; }
    return Hit {};
}

// Two bytes of the literal at a fixed distance, and its first bytes as a
// word. Requiring all of them rules out most places in text that repeats
// the first byte. The fold bits select lower case.
struct LiteralProbe {
    gap: i64 = 0,
    first: u64 = 0, first_fold: u64 = 0,
    last: u64 = 0, last_fold: u64 = 0,
    head: u64 = 0, head_fold: u64 = 0, head_mask: u64 = 0,
}

inline fn repeated(byte: u8) -> u64 { (byte as u64) * 0x0101010101010101 }

inline fn fold_bits(p: const Program&, byte: u8) -> u64 {
    if p.ascii_fold && byte >= 'a' && byte <= 'z' { 0x2020202020202020 } else { 0 }
}

fn literal_probe(p: const Program&) -> LiteralProbe {
    // Some letters also match scalars of other lengths. Bytes after such
    // a letter have no fixed distance.
    var size = 0;
    while size < p.literal.len && folded_start(p.literal[size],p.extended_fold) == 0 { size += 1; }
    if size < 2 { return LiteralProbe {}; }
    let last = p.literal[size-1];
    var probe = LiteralProbe {
        gap:size-1, first:repeated(p.literal[0]), first_fold:fold_bits(p,p.literal[0]),
        last:repeated(last), last_fold:fold_bits(p,last), ..
    };
    for i in min(size,8) {
        let lane: u64 = (255 as u64) << (8*i);
        probe.head |= repeated(p.literal[i]) & lane;
        probe.head_fold |= fold_bits(p,p.literal[i]) & lane;
        probe.head_mask |= lane;
    }
    probe
}

// Find the two bytes, or a place in the last sixteen bytes before PAST or
// after it. The text must continue for gap+16 bytes from there.
fn next_pair(text: const u8[:], start: i64, past: i64, gap: i64,
             first: u64, first_fold: u64, last: u64, last_fold: u64) -> i64 {
    const LOW: u64 = 0x7f7f7f7f7f7f7f7f;
    var i = start;
    while i < past {
        let a = text[i..i+16];
        let b = text[i+gap..i+gap+16];
        let x = ((binary::u64le(a,0) | first_fold) ^ first) | ((binary::u64le(b,0) | last_fold) ^ last);
        let y = ((binary::u64le(a,8) | first_fold) ^ first) | ((binary::u64le(b,8) | last_fold) ^ last);
        // lanes::zero of both words at once. Most text has no pair in either.
        if ((((x & LOW)+LOW) | x) & (((y & LOW)+LOW) | y) | LOW) != 0xffffffffffffffff {
            let hit = lanes::zero(x);
            return if hit != 0 { i+ctz(hit)/8 } else { i+8+ctz(lanes::zero(y))/8 };
        }
        i += 16;
    }
    i
}

fn next_probe(text: const u8[:], start: i64, past: i64, q: const LiteralProbe&) -> i64 {
    var i = start;
    loop {
        i = next_pair(text,i,past,q.gap,q.first,q.first_fold,q.last,q.last_fold);
        if i >= past || (((binary::u64le(text,i) | q.head_fold) ^ q.head) & q.head_mask) == 0 { return i; }
        i += 1;
    }
    i
}

fn scan_literal(p: const Program&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    var n = if it.resume < 0 { 0 } else { it.matched };
    var i = if it.resume < 0 { it.at } else { it.resume };
    var converted = if it.resume < 0 { it.at } else { it.converted };
    it.resume = -1;
    var check = if deadline_ns > 0 { i+4096 } else { end+1 };
    let first = p.literal[0];
    let needle = repeated(first);
    let fold = fold_bits(p,first);
    let alt = folded_start(first,p.extended_fold);
    let probe = literal_probe(p);
    while i < end {
        if probe.gap > 0 && n == 0 { i = next_probe(text,i,min(check,end-probe.gap-32),probe); }
        if i >= check {
            if clock_ns() >= deadline_ns {
                it.resume = i;
                it.matched = n;
                it.converted = converted;
                return Hit { start:-2, .. };
            }
            check = i+4096;
        }
        if n == 0 && i+8 <= end {
            let word = binary::u64le(text,i);
            var candidates = lanes::zero((word | fold) ^ needle);
            if alt != 0 { candidates |= lanes::zero(word ^ alt); }
            if candidates == 0 { i += 8; continue; }
            i += ctz(candidates) / 8;
        }
        var b = text[i];
        if p.extended_fold && b >= 128 {
            b,i = folded_byte(text,i,end);
            if b < 128 { converted = i; }
        } else { i += 1; }
        if p.ascii_fold && b >= 'A' && b <= 'Z' { b += 32; }
        while n > 0 && b != p.literal[n] { n = p.failures[n - 1]; }
        if b == p.literal[n] { n += 1; }
        if n == p.literal.len {
            var begin = i-n;
            if converted > begin {
                begin = i;
                for _ in n { begin = hx::prev_char(text,begin); }
            }
            if valid_boundaries(p,text,begin,i) { return Hit { start:begin, end:i, .. }; }
            n = p.failures[n-1];
        }
    }
    return Hit {};
}

fn alternative_rank(p: const Program&, terminal: i64, text: const u8[:], start: i64, end: i64) -> i64 {
    let ranks = p.endings[terminal].ranks;
    var best = ranks[0];
    for mask in 1..4 {
        let rank = ranks[mask];
        if rank < 0 || (best >= 0 && rank >= best) { continue; }
        if (mask & 1) != 0 && !check_assertion(text,start,BOUNDARY,p.literal_flags) { continue; }
        if (mask & 2) != 0 && !check_assertion(text,end,BOUNDARY,p.literal_flags) { continue; }
        best = rank;
    }
    return best;
}

// The earliest start wins. At a shared start the first matching branch
// in the regex wins, even if a later branch is longer. Keep byte offsets
// for the last longest-pattern scalars so Unicode folds need no rescans.
fn scan_alternatives(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
                     end: i64, deadline_ns: i64) -> Hit {
    var state = if it.resume < 0 { 0 } else { it.matched };
    var slot = if it.resume < 0 { 0 } else { it.converted };
    var at = if it.resume < 0 { it.at } else { it.resume };
    var best = if it.resume < 0 { Hit {} } else { it.best };
    var priority = if it.resume < 0 { -1 } else { it.priority };
    it.resume = -1;
    if m.starts.len < p.longest { m.starts.resize(p.longest,0); }
    var check = if deadline_ns > 0 { at+4096 } else { end+1 };
    while at < end {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.matched = state;
                it.converted = slot;
                it.best = best;
                it.priority = priority;
                return Hit { start:-2, .. };
            }
            check = at+4096;
        }
        if state == 0 {
            let limit = min(check,end);
            at = skip_to_prefix(p,text,at,limit);
            if at >= limit { continue; }
        }
        let ch,next = hx::decode_char(text,at);
        if next > end { break; }
        m.starts[slot] = at;
        slot += 1;
        if slot == p.longest { slot = 0; }
        if text[at] >= 128 && next == at+1 { state = 0; }
        else { state = prefix_step(p,state,fold(ch,p.literal_flags)); }
        at = next;
        var id = p.prefixes[state].output;
        while id != 0 {
            let prefix = p.prefixes[id];
            let index = slot-prefix.depth;
            let start = m.starts[if index < 0 { index+p.longest } else { index }];
            if best.start >= 0 && start > best.start { break; }
            let rank = alternative_rank(p,prefix.terminal,text,start,at);
            if rank >= 0 {
                if start != best.start || rank < priority {
                    best = Hit { start:start,end:at, .. };
                    priority = rank;
                }
                break;
            }
            id = p.prefixes[prefix.failure].output;
        }
        if best.start >= 0 {
            if state == 0 { break; }
            let prefix = p.prefixes[state];
            let index = slot-prefix.depth;
            let earliest = m.starts[if index < 0 { index+p.longest } else { index }];
            if earliest > best.start || (earliest == best.start && prefix.earliest >= priority) { break; }
        }
    }
    return best;
}

// An unanchored, nonempty class run has no assertion to check at either
// edge. A short run cannot contain a longer match, and the ASCII portion
// of the initial-byte table is exact for this single predicate.
fn scan_class(p: const Program&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    let run = p.run;
    let op = p.ops[run.atom];
    let byte = (op.flags & BYTE_MATCH) != 0;
    let high = if !run.greedy { run.low } else if run.high < 0 { end } else { run.high };
    var at = if it.resume < 0 { it.at } else { it.resume };
    var start = if it.resume < 0 { it.at } else { it.converted };
    var count = if it.resume < 0 { 0 } else { it.matched };
    it.resume = -1;
    var limit = if deadline_ns > 0 { min(at+1024,end) } else { end };
    while at < end {
        if at >= limit {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.converted = start;
                it.matched = count;
                return Hit { start:-2, .. };
            }
            limit = min(at+1024,end);
        }
        if count == 0 {
            at = skip_to_prefix(p,text,at,limit);
            if at >= limit { continue; }
            start = at;
        }
        let stop = at+min(limit-at,high-count);
        let before = at;
        while at < stop && (text[at] < 128 || byte) && p.leading[text[at]] { at += 1; }
        count += at-before;
        if count == high { break; }
        if at >= limit { continue; }
        var next = at+1;
        if !byte && text[at] >= 128 {
            let ch,past = hx::decode_char(text,at);
            if past > end { break; }
            if past > next && class_contains(p,op.value,ch) {
                at = past;
                count += 1;
                if count == high { break; }
                continue;
            }
            next = past;
        }
        if count >= run.low { break; }
        count = 0;
        at = next;
    }
    if count >= run.low { return Hit { start:start, end:at, .. }; }
    return Hit {};
}

// Only the earliest eligible start can win. Extend it until the longest
// admissible end is known (or the first one for a lazy quantifier). If a
// bounded window reaches its maximum with no valid end, slide the start
// over previously tested scalars. Each scalar enters and leaves at most
// once, including near misses such as 2047 characters against .{2048}.
fn scan_run(p: const Program&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    let run = p.run;
    let op = p.ops[run.atom];
    let byte = (op.flags & BYTE_MATCH) != 0;
    var at = if it.resume < 0 { it.at } else { it.resume };
    var start = if it.resume < 0 { it.at } else { it.converted };
    var count = if it.resume < 0 { 0 } else { it.matched };
    var best = if it.resume < 0 { Hit {} } else { it.best };
    var sliding = it.resume >= 0 && it.sliding;
    it.resume = -1;
    var check = if deadline_ns > 0 { at+1024 } else { end+1 };
    while at <= end {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.converted = start;
                it.matched = count;
                it.best = best;
                it.sliding = sliding;
                return Hit { start:-2, .. };
            }
            check = at+1024;
        }
        if sliding {
            start = if byte { start+1 } else { hx::next_char(text,start) };
            count -= 1;
            sliding = count > 0 && run.before >= 0 &&
                      !check_assertion(text,start,run.before,run.before_flags);
            // Advancing the left edge can traverse an entire bounded
            // window while the right edge is fixed. Count both edges.
            if deadline_ns > 0 { check -= 1; }
            continue;
        }
        if count == 0 {
            let limit = min(check,end);
            if p.anchored && at > 0 {
                if !p.multiline { break; }
                at = skip_to_line(text,at,limit,p.crlf);
            } else if run.low > 0 && p.filter_start {
                at = skip_to_prefix(p,text,at,limit);
            }
            start = at;
            if at >= check { continue; }
        }
        let eligible = count > 0 || run.before < 0 || check_assertion(text,at,run.before,run.before_flags);
        if eligible && count >= run.low &&
           (run.after < 0 || check_assertion(text,at,run.after,run.after_flags)) {
            best = Hit { start:start,end:at, .. };
            if !run.greedy { return best; }
        }
        if at == end { break; }
        if count == run.high {
            if best.start >= 0 { break; }
            sliding = true;
            continue;
        }
        var ch: i64 = text[at];
        var next = at+1;
        if !byte && ch >= 128 { ch,next = hx::decode_char(text,at); }
        if next > end { break; }
        if eligible && (byte || text[at] < 128 || next > at+1) && consumes(p,op,ch) {
            count += 1;
        } else {
            if best.start >= 0 { break; }
            count = 0;
        }
        at = next;
    }
    return best;
}

// Materialize the same capture trail as the Thompson machine. Folded
// scalar offsets use the original UTF-8 positions from the KMP ring.
fn captured_hit(p: const Program&, m: Machine&, text: const u8[:], hit: Hit, origin: i64) -> Hit {
    m.saved.clear();
    var last = hit.end;
    if p.run.last_group >= 0 && p.run.last_group < p.groups.len && hit.start < hit.end {
        last = if (p.ops[p.run.atom].flags & BYTE_MATCH) != 0 { hit.end-1 }
               else { hx::prev_char(text,hit.end) };
    }
    let folded_gap = p.wildcard.left > 0 && p.extended_fold;
    let map = p.capture_offsets.len > 0 &&
              (folded_gap || (p.run.atom >= 0 && hit.end-hit.start != p.run.high));
    if map && folded_gap {
        // Only visit the two literals. The gap may span the document.
        m.starts.resize(p.literal.len+2,0);
        var left = hit.start;
        var right = hit.end;
        for i in p.wildcard.left {
            m.starts[i] = left;
            left = hx::next_char(text,left);
        }
        m.starts[p.wildcard.left] = left;
        for i in p.literal.len-p.wildcard.left {
            m.starts[p.literal.len+1-i] = right;
            right = hx::prev_char(text,right);
        }
        m.starts[p.wildcard.left+1] = right;
    } else if map {
        m.starts.clear();
        var at = hit.start;
        while at < hit.end {
            m.starts.push(at);
            at = hx::next_char(text,at);
        }
        m.starts.push(at);
    }
    for slot in 2..p.groups.len*2 {
        var pos = if slot%2 == 0 { hit.start } else { hit.end };
        if p.capture_offsets.len > 0 {
            let offset = p.capture_offsets[slot];
            if offset < 0 { continue; }
            if map { pos = m.starts[offset]; }
            else if p.wildcard.left > 0 && offset > p.wildcard.left {
                pos = hit.end-(p.literal.len+1-offset);
            } else if p.symbols.len == 0 { pos = hit.start+offset; }
            else if offset == p.symbols.len { pos = hit.end; }
            else { pos = m.starts[(origin+offset)%p.symbols.len]; }
        } else if p.run.last_group >= 0 && slot/2 >= p.run.last_group {
            if hit.start == hit.end { continue; }
            if slot%2 == 0 { pos = last; }
        }
        m.saved.push(Capture { slot:slot,pos:pos,prev:m.saved.len-1 });
    }
    return Hit { start:hit.start,end:hit.end,trail:m.saved.len-1 };
}

fn scan_match(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
              end: i64, capture: bool, deadline_ns: i64) -> Hit {
    if it.at < 0 || it.at > end || end > text.len || p.error.len > 0 { return Hit {}; }
    if p.literal.len != 0 || p.symbols.len != 0 || p.prefixes.len != 0 || p.run.atom >= 0 {
        let hit = if p.wildcard.left > 0 { scan_wildcard(p,text,it,end,deadline_ns) }
                  else if p.literal.len != 0 { scan_literal(p,text,it,end,deadline_ns) }
                  else if p.symbols.len != 0 { scan_symbols(p,m,text,it,end,deadline_ns) }
                  else if p.prefixes.len != 0 { scan_alternatives(p,m,text,it,end,deadline_ns) }
                  else if p.filter_start && p.run.low > 0 && p.run.before < 0 &&
                          p.run.after < 0 && p.ops[p.run.atom].kind == Kind.Class {
                      scan_class(p,text,it,end,deadline_ns)
                  } else { scan_run(p,text,it,end,deadline_ns) };
        if capture && p.groups.len > 1 && hit.start >= 0 { return captured_hit(p,m,text,hit,it.converted); }
        return hit;
    }
    // Searching from every possible starting point can create many
    // independent capture histories. For a large program, keep only the
    // start byte until a match wins. Replay from that one position up to
    // the known end. Assertions in both passes still see the full input.
    if !capture || p.groups.len == 1 || p.ops.len <= 128 {
        return scan_nfa(p,m,text,it,end,capture,deadline_ns);
    }
    if it.capture_start < 0 {
        let span = scan_nfa(p,m,text,it,end,false,deadline_ns);
        if span.start < 0 { return span; }
        it.capture_start = span.start;
        it.capture_end = span.end;
    }
    let stop = it.capture_end;
    let hit = scan_nfa(p,m,text,it,stop,true,deadline_ns);
    if hit.start != -2 {
        it.capture_start = -1;
        it.capture_end = -1;
    }
    return hit;
}

fn scan_nfa(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
            end: i64, capture: bool, deadline_ns: i64) -> Hit {
    let replay = it.capture_start >= 0;
    let last_start = end-p.min_bytes;
    var at = if replay { it.capture_start } else { it.at };
    var best = Hit {};
    if it.resume >= 0 {
        at = it.resume;
        best = it.best;
        it.resume = -1;
    } else {
        m.queue.clear();
        m.saved.clear();
        m.reclaim_at = 32768;
        if m.seen.len < p.ops.len { m.seen.resize(p.ops.len,0); }
        m.epoch += 1;
    }
    // Pause only between completed transitions. At that point m.seen and
    // m.queue describe precisely the threads at this byte, including ones
    // which could extend or supersede an earlier lower-priority acceptance.
    // Large alternations and bounded repeats need more frequent checks.
    let stride = if deadline_ns > 0 { clamp(131072 / max(1,p.ops.len),1,4096) } else { 0 };
    var check = if deadline_ns > 0 { at + stride } else { end+1 };
    while at <= end {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.best = best;
                return Hit { start:-2, .. };
            }
            check = at + stride;
        }
        if m.queue.len == 0 && at > last_start { break; }
        if best.start < 0 && at <= last_start && (!replay || at == it.capture_start) {
            if !replay && m.queue.len == 0 && at < end {
                // Assertions see the entire document, even for a shorter
                // search range. Never skip over live higher-priority paths.
                if at > 0 && p.end_window >= 0 && at < text.len-p.end_window {
                    let bound = text.len-p.end_window;
                    let first = if p.byte_mode { bound } else { hx::floor_char(text,bound) };
                    if first > at {
                        at = first;
                        m.epoch += 1;
                        continue;
                    }
                }
                let previous = at;
                let limit = min(check,last_start);
                if p.anchored && at > 0 {
                    if !p.multiline { break; }
                    at = skip_to_line(text,at,limit,p.crlf);
                } else if p.filter_start {
                    at = skip_to_prefix(p,text,at,limit);
                }
                // Failed assertions may have marked this epoch even with
                // no live threads. A skipped position is a new closure.
                if at != previous { m.epoch += 1; }
                if at >= check { continue; }
            }
            enqueue(p,m,text,at,Thread { pc: p.entry, start: at, .. },capture);
        }
        let ch, scalar_end = hx::decode_char(text,at);
        let following = if p.byte_mode { at+1 } else { scalar_end };
        let active = m.queue.len;
        m.epoch += 1;
        for i in active {
            let thread = m.queue[i];
            // grep-regex accepts byte-mode subexpressions mixed with
            // Unicode atoms. Keep the Unicode thread in priority order
            // while its scalar's remaining continuation bytes pass.
            if p.byte_mode && thread.until > at {
                if thread.until > following { m.queue.push(thread); }
                else { enqueue(p,m,text,following,thread,capture); }
                continue;
            }
            let op = p.ops[thread.pc];
            if op.kind == Kind.Accept {
                best = Hit { start: thread.start, end: at, trail: thread.trail };
                // Threads already queued for the next scalar have higher
                // priority and may extend this match. All the rest lose.
                break;
            }
            if at >= end || following > end { continue; }
            let byte = (op.flags & BYTE_MATCH) != 0;
            if !byte && text[at] >= 128 && scalar_end == at+1 { continue; }
            if consumes(p,op,if byte { text[at] as i64 } else { ch }) {
                let target = if byte { following } else { scalar_end };
                let next = Thread { pc:op.next,start:thread.start,trail:thread.trail,until:target };
                if target > following { m.queue.push(next); }
                else { enqueue(p,m,text,following,next,capture); }
            }
        }
        if at == end || following <= at { break; }
        let live = m.queue.len - active;
        if live == 0 && (best.start >= 0 || replay) { break; }
        for i in live { m.queue[i] = m.queue[active + i]; }
        m.queue.pop_n(active);
        if capture { compact_captures(m,best,p.groups.len); }
        at = following;
    }
    return best;
}

fn find_match(p: const Program&, m: Machine&, text: const u8[:],
              start: i64, end: i64, capture: bool) -> Hit {
    var it = Iter { at:start, .. };
    return scan_match(p,m,text,it,end,capture,0);
}

// Suppress empty matches touching the preceding match. All empty matches
// advance to the next scalar, including a final empty match at EOF.
fn next_match(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
              end: i64, capture: bool, deadline_ns: i64 = 0) -> Hit {
    while it.at <= end {
        let hit = scan_match(p,m,text,it,end,capture,deadline_ns);
        if hit.start == -2 { return hit; }
        if hit.start < 0 { break; }
        if hit.start == hit.end {
            it.at = if hit.end >= end { end + 1 } else { hx::next_char(text,hit.end) };
            if hit.end == it.last_end { continue; }
        } else { it.at = hit.end; }
        it.last_end = hit.end;
        return hit;
    }
    it.at = end + 1;
    return Hit {};
}

// Incremental workspace search. A deadline of zero drains the current
// match. On -2 keep the machine, iterator, pattern and input unchanged for
// the next call. Reset the iterator to Iter {} to start a different file.
fn resume_match(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
                deadline_ns: i64) -> Hit {
    return next_match(p,m,text,it,text.len,false,deadline_ns);
}
