// Searches with a compiled program. Most of them find the end of a match
// with the table of automaton.goose, and its start with the same table read
// backwards. The general matcher below takes captures, short texts and the
// patterns that need too many rows. Every assertion sees the original
// document, also if a search is limited to one selection.
namespace hxre;

import std;
import os;
import binary;
import stdx.byte_lanes;
import core.chars;
import core.line_ending;
import core.search.automaton;
import core.search.classes;
import core.search.compiler;
import core.search.literal;
import core.search.machine;
import core.search.program;

// Prioritized NFA evaluation. At each UTF-8 scalar boundary the first
// thread reaching an instruction wins, keeping memory bounded by program
// size instead of exploring a backtracking tree.
//
// Traverse epsilon transitions in priority order. Delaying the second arm
// of each split on a stack avoids recursion for deep or nullable repeats.
fn enqueue(p: const Program&, m: Machine&, text: const u8[:], at: i64,
           initial: Thread, capture: bool) {
    var thread = initial;
    loop {
        while m.seen[thread.pc] != m.epoch {
            m.seen[thread.pc] = m.epoch;
            let op = p.ops[thread.pc];
            if op.kind == Kind.Split {
                if m.seen[op.value] != m.epoch {
                    m.pending.push(Thread { pc: op.value, start: thread.start, trail: thread.trail, .. });
                }
            } else if op.kind == Kind.Look {
                if !check_assertion(text, at, op.value, op.flags) { break; }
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
    capture_slots(m, trail, count);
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
    mark_trail(m, best.trail);
    for i in m.queue.len {
        let trail = m.queue[i].trail;
        mark_trail(m, trail);
    }
    m.compact.clear();
    for i in m.saved.len {
        let c = m.saved[i];
        if c.slot >= 0 { continue; }
        let prev = if c.prev < 0 { -1 } else { m.saved[c.prev].prev };
        m.saved[i].prev = m.compact.len;
        m.compact.push(Capture { slot: -c.slot, pos: c.pos, prev: prev });
    }
    if best.trail >= 0 { best.trail = m.saved[best.trail].prev; }
    for &thread in m.queue {
        if thread.trail >= 0 { thread.trail = m.saved[thread.trail].prev; }
    }
    m.saved.clear();
    m.saved.append(m.compact);
    m.reclaim_at = max(32768, m.saved.len*2);
}

// Drop superseded capture writes on long repeats. A capture history then
// costs at most two entries per group per live thread.
fn compact_captures(m: Machine&, best: Hit&, count: i64) {
    if m.saved.len <= 8192 { return; }
    if m.saved.len <= 4 * (m.queue.len + 1) * count {
        if m.saved.len >= m.reclaim_at { reclaim_trails(m, best); }
        return;
    }
    m.compact.clear();
    best.trail = compact_one(m, best.trail, count);
    for i in m.queue.len {
        let old = m.queue[i].trail;
        let fresh = compact_one(m, old, count);
        m.queue[i].trail = fresh;
    }
    m.saved.clear();
    m.saved.append(m.compact);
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
                    let word = binary::u64le(text, at);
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
        let word = binary::u64le(text, at-1);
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
    var start = if it.resume < 0 { it.at } else { it.span.start };
    var count = if it.resume < 0 { 0 } else { it.state };
    it.phase = Phase.Window;
    var best = if it.resume < 0 { Hit {} } else { it.best };
    var sliding = it.resume >= 0 && it.sliding;
    it.resume = -1;
    var check = if deadline_ns > 0 { at+1024 } else { end+1 };
    while at <= end {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.span.start = start;
                it.state = count;
                it.best = best;
                it.sliding = sliding;
                return Hit { start: PAUSED, .. };
            }
            check = at+1024;
        }
        if sliding {
            start = if byte { start+1 } else { hx::next_char(text, start) };
            count -= 1;
            sliding = count > 0 && run.before >= 0 &&
                      !check_assertion(text, start, run.before, run.before_flags);
            // Advancing the left edge can traverse an entire bounded
            // window while the right edge is fixed. Count both edges.
            if deadline_ns > 0 { check -= 1; }
            continue;
        }
        if count == 0 {
            let limit = min(check, end);
            if p.anchored && at > 0 {
                if !p.multiline { break; }
                at = skip_to_line(text, at, limit, p.crlf);
            } else if run.low > 0 && p.filter_start {
                at = skip_to_prefix(p, text, at, limit);
            }
            start = at;
            if at >= check { continue; }
        }
        let eligible = count > 0 || run.before < 0 || check_assertion(text, at, run.before, run.before_flags);
        if eligible && count >= run.low &&
           (run.after < 0 || check_assertion(text, at, run.after, run.after_flags)) {
            best = Hit { start: start, end: at, .. };
            if !run.greedy { return best; }
        }
        if at == end { break; }
        if count == run.high {
            if best.found() { break; }
            sliding = true;
            continue;
        }
        var ch: i64 = text[at];
        var next = at+1;
        if !byte && ch >= 128 { ch, next = hx::decode_char(text, at); }
        if next > end { break; }
        if eligible && (byte || text[at] < 128 || next > at+1) && consumes(p, op, ch) {
            count += 1;
        } else {
            if best.found() { break; }
            count = 0;
        }
        at = next;
    }
    return best;
}

fn scan_nfa(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
            end: i64, capture: bool, deadline_ns: i64) -> Hit {
    let replay = it.phase == Phase.Captures;
    let last_start = end-p.min_bytes;
    var at = if replay { it.span.start } else { it.at };
    var best = Hit {};
    if it.resume >= 0 {
        at = it.resume;
        best = it.best;
        it.resume = -1;
    } else {
        if !replay { it.phase = Phase.Threads; }
        m.queue.clear();
        m.saved.clear();
        m.reclaim_at = 32768;
        if m.seen.len < p.ops.len { m.seen.resize(p.ops.len, 0); }
        m.epoch += 1;
    }
    // Pause only between completed transitions. At that point m.seen and
    // m.queue describe precisely the threads at this byte, including ones
    // which could extend or supersede an earlier lower-priority acceptance.
    // Large alternations and bounded repeats need more frequent checks.
    let stride = if deadline_ns > 0 { clamp(131072 / max(1, p.ops.len), 1, 4096) } else { 0 };
    var check = if deadline_ns > 0 { at + stride } else { end+1 };
    while at <= end {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.resume = at;
                it.best = best;
                return Hit { start: PAUSED, .. };
            }
            check = at + stride;
        }
        if m.queue.len == 0 && at > last_start { break; }
        if !best.found() && at <= last_start && (!replay || at == it.span.start) {
            if !replay && m.queue.len == 0 && at < end {
                let next, ready = next_start(p, text, it, at, end);
                if next < 0 { break; }
                // Failed assertions may have marked this epoch even with
                // no live threads. A skipped position is a new closure.
                if next != at { m.epoch += 1; at = next; }
                if !ready { check = at; }
                if at >= check { continue; }
            }
            enqueue(p, m, text, at, Thread { pc: p.entry, start: at, .. }, capture);
        }
        let ch, scalar_end = hx::decode_char(text, at);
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
                else { enqueue(p, m, text, following, thread, capture); }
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
            if consumes(p, op, if byte { text[at] } else { ch }) {
                let target = if byte { following } else { scalar_end };
                let next = Thread { pc: op.next, start: thread.start, trail: thread.trail, until: target };
                if target > following { m.queue.push(next); }
                else { enqueue(p, m, text, following, next, capture); }
            }
        }
        if at == end || following <= at { break; }
        let live = m.queue.len - active;
        if live == 0 && (best.found() || replay) { break; }
        for i in live { m.queue[i] = m.queue[active + i]; }
        m.queue.pop_n(active);
        if capture { compact_captures(m, best, p.groups.len); }
        at = following;
    }
    return best;
}

const QUANTUM = 4096;
// Instructions to follow for new rows before a look at the clock.
const EFFORT = 4096;
// Literals are found much faster than other text is matched.
const LITERAL_QUANTUM = 16384;

fn needle_of(p: const Program&, it: const Iter&) -> const Needle& {
    if it.measured { return it.needle; }
    return p.needles[0];
}

// The next place from START where a match can begin, or -1. The second result
// is false if the search for a literal has to go on after a look at the clock.
fn next_start(p: const Program&, text: const u8[:], it: Iter&, start: i64, end: i64) -> i64, bool {
    var at = start;
    if p.anchored && !p.multiline && at > 0 { return -1, true; }
    if p.needles.len > 0 {
        if it.sought < 0 && end-at >= MEASURED {
            measure_needles(p, text[at..end], it.needle);
            it.measured = true;
        }
        let needle .= needle_of(p, it);
        if it.sought < at { it.sought = at; it.sighted = false; }
        if !it.sighted {
            let past = end-(needle.past-needle.first)+1;
            let stop = min(past, it.sought+LITERAL_QUANTUM);
            if it.sought < stop {
                it.sought = find_literal(p, needle, text, it.sought, stop);
                it.sighted = it.sought < stop;
            }
            if it.sought >= past { return -1, true; }
            if needle.before.bytes >= 0 {
                at = max(at, it.sought-needle.before.bytes);
                while !p.byte_mode && at < it.sought && (text[at] & 192) == 128 { at += 1; }
            } else if !needle.before.breaks { at += hx::line_start(text[at..it.sought], it.sought-at); }
            if !it.sighted { return at, false; }
        }
    }
    if p.end_window >= 0 && at > 0 && at < text.len-p.end_window {
        let bound = text.len-p.end_window;
        at = max(at, if p.byte_mode { bound } else { hx::floor_char(text, bound) });
    }
    let limit = min(end, at+QUANTUM);
    if p.anchored { if at > 0 { at = skip_to_line(text, at, limit, p.crlf); } }
    else if p.filter_start && p.needles.len == 0 { at = skip_to_prefix(p, text, at, limit); }
    return (if at > end-p.min_bytes { -1 } else { at }), true;
}

// Follow rows while they need no attention. Returns the place, the row before
// the byte there, and its entry for that byte unless the place is STOP.
fn follow(table: const i32[:], classes: const u16[256]&, text: const u8[:],
          start: i64, stop: i64, first: i64) -> i64, i64, i64 {
    var at = start;
    var row = first;
    while at+4 <= stop {
        let bytes = text[at..at+4];
        let a = table[row+classes[bytes[0]]];
        if a < 0 { return at, row, a; }
        let b = table[a+classes[bytes[1]]];
        if b < 0 { return at+1, a, b; }
        let c = table[b+classes[bytes[2]]];
        if c < 0 { return at+2, b, c; }
        let d = table[c+classes[bytes[3]]];
        if d < 0 { return at+3, c, d; }
        at += 4;
        // The processor can predict that a row leads to itself. It then
        // need not wait for one lookup before the next.
        if a == row && d == row {
            while at < stop && table[row+classes[text[at]]] == row { at += 1; }
        }
        row = d;
    }
    while at < stop {
        let next = table[row+classes[text[at]]];
        if next < 0 { return at, row, next; }
        row = next;
        at += 1;
    }
    return at, row, UNKNOWN;
}

fn suspend(it: Iter&, phase: Phase, at: i64, row: i64) {
    it.phase = phase;
    it.resume = at;
    it.state = row;
}

// A try reads text that the scan has to read again if it fails. That may
// cost some part of the work, so count what it saves and loses in bytes.
fn count_try(m: Machine&, from: i64, start: i64, read: i64) {
    m.spare = min(m.spare+(start-from)/2-read, 4096);
}

fn is_idle(s: State) -> bool { s.first == s.past }

// The first match from it.at. Its end can be known before its start. It is
// paused at the deadline.
fn scan_forward(p: const Program&, m: Machine&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    let resumed = it.phase == Phase.Forward;
    var at = if resumed { it.resume } else { it.at };
    var row = if resumed { it.state } else { first_row(p, m, side_before(text, at, m.looks) as u8, Task.Search) };
    // Where the try started that is under way.
    var origin = if resumed { it.best.start } else { -1 };
    var best = if resumed { it.best.end } else { -1 };
    var idle = is_idle(m.states[row >> m.shift]);
    var check = if deadline_ns > 0 { at+QUANTUM } else { end+1 };
    loop {
        if at >= check {
            if clock_ns() >= deadline_ns {
                it.best = Hit { start: origin, end: best, .. };
                suspend(it, Phase.Forward, at, row);
                return Hit { start: PAUSED, .. };
            }
            check = at+QUANTUM;
        }
        let stop = min(end, check);
        if idle && m.skips && at < end {
            let next, ready = next_start(p, text, it, at, end);
            if next < 0 { return Hit {}; }
            if next > at {
                at = next;
                row = first_row(p, m, side_before(text, at, m.looks) as u8, Task.Search);
            }
            if !ready || at >= check { if deadline_ns > 0 { check = at; } continue; }
        }
        // No thread is under way. If one that starts at the next place where
        // that is possible gets to a match, then this is the first match.
        if idle && m.spare >= 0 && at >= it.tried {
            let same = if m.skips { row | STOP } else { row };
            while at < stop && m.table[row+m.classes[text[at]]] == same { at += 1; }
            if at == stop && stop < end { continue; }
            if at < end {
                let class, past = class_at(m, text, at);
                m.position = at;
                let next = step(p, m, row, class);
                if m.failed { return Hit {}; }
                let s = row_state(m, next);
                if is_idle(s) && !s.matched {
                    if past > end { return Hit {}; }
                    at = past;
                    row = next & ROW_MASK;
                    continue;
                }
                origin = at;
                row = first_row(p, m, side_before(text, at, m.looks) as u8, Task.Try);
                idle = false;
            }
        }
        var next = UNKNOWN as i64;
        at, row, next = follow(m.table, m.classes, text, at, stop, row);
        if at == stop && stop < end { continue; }
        var past = at+1;
        if next == UNKNOWN || next == WIDE {
            let class, after = class_at(m, text, at);
            past = after;
            m.position = at;
            next = step(p, m, row, class);
            if m.effort > EFFORT && deadline_ns > 0 { check = at; m.effort = 0; }
        }
        if m.failed { return Hit {}; }
        let s = row_state(m, next);
        if s.matched { best = at; }
        idle = is_idle(s);
        if past > end || (idle && !s.searching) {
            if origin < 0 || best >= 0 {
                if best >= 0 { count_try(m, it.at, best, 0); }
                return Hit { start: origin, end: best, .. };
            }
            count_try(m, max(it.at, it.tried), origin, at-origin);
            it.tried = at+1;
            at = origin;
            origin = -1;
            row = first_row(p, m, side_before(text, at, m.looks) as u8, Task.Search);
            idle = true;
            continue;
        }
        at = past;
        row = next & ROW_MASK;
        // The same marked row often follows, as in a run of letters.
        let bound = if idle { min(stop, it.sought) } else { stop };
        let from = at;
        while at < bound && m.table[row+m.classes[text[at]]] == next { at += 1; }
        if s.matched && at > from { best = at-1; }
    }
}

// The first place from which the program matches up to it.best.end.
fn scan_backward(p: const Program&, m: Machine&, text: const u8[:], it: Iter&, deadline_ns: i64) -> i64 {
    var at = it.resume;
    var row = it.state;
    var best = it.best.start;
    var check = if deadline_ns > 0 { at-QUANTUM } else { -1 };
    loop {
        let stop = max(it.at, check);
        while at > stop {
            let next = m.table[row+m.classes[text[at-1]]];
            if next < 0 { break; }
            row = next;
            at -= 1;
        }
        if at <= check {
            if clock_ns() >= deadline_ns {
                it.best.start = best;
                suspend(it, Phase.Backward, at, row);
                return PAUSED;
            }
            check = at-QUANTUM;
        }
        let class, before = class_before(m, text, at);
        m.position = at;
        let next = step(p, m, row, class);
        if m.effort > EFFORT && deadline_ns > 0 { check = at; m.effort = 0; }
        if m.failed { return -1; }
        let s = row_state(m, next);
        if s.matched { best = at; }
        if at == it.at || s.first == s.past { return best; }
        at = before;
        row = next & ROW_MASK;
        let from = at;
        while at > stop && m.table[row+m.classes[text[at-1]]] == next { at -= 1; }
        if s.matched && at < from { best = at+1; }
    }
}

fn scan_table(p: const Program&, m: Machine&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    if it.phase != Phase.Backward {
        let found = scan_forward(p, m, text, it, end, deadline_ns);
        if found.start != -1 || found.end < 0 { return found; }
        it.best = found;
        suspend(it, Phase.Backward, found.end, first_row(p, m, side_after(text, found.end, m.looks) as u8, Task.Retrace));
    }
    let start = scan_backward(p, m, text, it, deadline_ns);
    Hit { start: start, end: it.best.end, .. }
}

// Short matches, tried from each place where one can start, with all rows
// there. The second result is false if the general scan has to do it: when a
// row is missing, at STOP, or when the tries read much text again and again.
fn scan_quickly(p: const Program&, m: Machine&, text: const u8[:], it: Iter&, end: i64, stop: i64) -> Hit, bool {
    let ended: i64 = ended_row(m);
    var hit = Hit {};
    var at = it.at;
    var from = at;
    while at < stop {
        if m.skips {
            let next, ready = next_start(p, text, it, at, end);
            if next < 0 { return Hit {}, true; }
            if !ready { return hit, false; }
            at = next;
        }
        let side = if m.looks == 0 { 0 } else { side_before(text, at, m.looks) };
        let same: i64 = m.initial[side];
        var next: i64 = m.initial[64+side];
        if same == UNKNOWN || next == UNKNOWN { return hit, false; }
        let idle = same & ROW_MASK;
        while at < stop && m.table[idle+m.classes[text[at]]] == same { at += 1; }
        hit.start = at;
        while at < stop {
            let row = next & ROW_MASK;
            let before = next;
            next = m.table[row+m.classes[text[at]]];
            // The processor can predict that a row leads to itself.
            if next == before { while at+1 < stop && m.table[row+m.classes[text[at+1]]] == next { at += 1; } }
            if next < 0 {
                if next == STOP { break; }
                if next == UNKNOWN || next == WIDE { return hit, false; }
                hit.end = at;
                if next == ended { return hit, true; }
            }
            at += 1;
        }
        if next != STOP { return hit, false; }
        if hit.end >= 0 { return hit, true; }
        count_try(m, from, hit.start, at-hit.start);
        if m.spare < 0 { return hit, false; }
        from = hit.start;
        at = hit.start+1;
    }
    return hit, false;
}

// A pattern that is one literal has nothing to follow after a sighting.
fn scan_literal(p: const Program&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    loop {
        let at, ready = next_start(p, text, it, it.at, end);
        if at < 0 { return Hit {}; }
        if ready {
            it.sighted = false;
            return Hit { start: it.sought, end: it.sought+p.needles[0].past-p.needles[0].first, .. };
        }
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return Hit { start: PAUSED, .. }; }
    }
}

// A table pays off after a while. Short texts are often matched once.
fn has_table(p: const Program&, m: Machine&, size: i64) -> bool {
    if p.byte_mode || p.ops.len > MAX_TABLE_OPS { return false; }
    if m.program != p.id { m.program = p.id; m.uses = 0; }
    if m.uses < 16 {
        m.uses += 1;
        if size < 1024 && m.uses < 16 { return false; }
        m.uses = 16;
        prepare_table(p, m);
    }
    !m.failed
}

fn find_span(p: const Program&, m: Machine&, text: const u8[:], it: Iter&, end: i64, deadline_ns: i64) -> Hit {
    if p.exact { return scan_literal(p, text, it, end, deadline_ns); }
    // A table would have a row for each length of a long repetition.
    let window = p.run.atom >= 0 && p.ops.len > 256;
    if it.phase == Phase.Forward || it.phase == Phase.Backward ||
       (it.phase == Phase.Fresh && !window && has_table(p, m, end-it.at)) {
        if it.phase == Phase.Fresh && m.spare >= 0 {
            let hit, done = scan_quickly(p, m, text, it, end, if deadline_ns > 0 { min(end, it.at+QUANTUM) } else { end });
            if done { return hit; }
        }
        let hit = scan_table(p, m, text, it, end, deadline_ns);
        if !m.failed { return hit; }
        it.phase = Phase.Fresh;
        it.resume = -1;
    }
    if p.run.atom >= 0 { return scan_run(p, text, it, end, deadline_ns); }
    scan_nfa(p, m, text, it, end, false, deadline_ns)
}

fn scan_match(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
              end: i64, capture: bool, deadline_ns: i64) -> Hit {
    if it.at < 0 || it.at > end || end > text.len || p.error.len > 0 { return Hit {}; }
    if it.phase != Phase.Captures {
        let span = find_span(p, m, text, it, end, deadline_ns);
        if span.start == -2 { return span; }
        it.phase = Phase.Fresh;
        it.resume = -1;
        if span.start < 0 || !capture || p.groups.len == 1 { return span; }
        it.phase = Phase.Captures;
        it.span = span;
    }
    // Searching from every possible starting point can create many
    // independent capture histories. Follow only the match that won.
    let hit = scan_nfa(p, m, text, it, it.span.end, true, deadline_ns);
    if hit.start != -2 { it.phase = Phase.Fresh; }
    return hit;
}

fn find_match(p: const Program&, m: Machine&, text: const u8[:],
              start: i64, end: i64, capture: bool) -> Hit {
    var it = Iter { at: start, .. };
    return scan_match(p, m, text, it, end, capture, 0);
}

// Suppress empty matches touching the preceding match. All empty matches
// advance to the next scalar, including a final empty match at EOF.
fn next_match(p: const Program&, m: Machine&, text: const u8[:], it: Iter&,
              end: i64, capture: bool, deadline_ns: i64 = 0) -> Hit {
    while it.at <= end {
        let hit = scan_match(p, m, text, it, end, capture, deadline_ns);
        if hit.paused() { return hit; }
        if !hit.found() { break; }
        if hit.start == hit.end {
            it.at = if hit.end >= end { end + 1 } else { hx::next_char(text, hit.end) };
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
    return next_match(p, m, text, it, text.len, false, deadline_ns);
}
