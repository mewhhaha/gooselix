// Port of helix-core/src/search.rs and the find/till and regex motions
// from helix-term/src/commands.rs. Byte gaps are the unit throughout.
namespace hx;

import std;
import binary;
import stdx.byte_lanes;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.movement;
import core.selection;
import core.search.compiler;
import core.search.matcher;
import core.search.program;

// Return the matching byte and the still-unfilled signed count. Looking for
// the leading UTF-8 byte in eight-byte words skips unrelated scalar values.
// U+FFFD needs the decoder because malformed input also maps to that value.
fn scan_char(text: const u8[:], ch: i64, start: i64, end: i64, delta: i64) -> i64, i64 {
    let forward = delta > 0;
    let step = if forward { 1 } else { -1 };
    var n = delta;
    var a = start;
    var b = end;
    if ch != 0xfffd && b-a >= 8 {
        let lead = if ch < 128 { ch } else if ch < 2048 { 0xc0 | (ch >> 6) }
                   else if ch < 65536 { 0xe0 | (ch >> 12) } else { 0xf0 | (ch >> 18) };
        let needle = (lead as u64)*0x0101010101010101;
        while a+8 <= b {
            let at = if forward { a } else { b-8 };
            if forward { a += 8; } else { b -= 8; }
            var bits = lanes::zero(binary::u64le(text, at)^needle);
            if bits == 0 { continue; }
            if ch < 128 {
                let hits = popcount(bits);
                if n > hits || n < -hits { n -= hits*step; continue; }
            }
            while bits != 0 {
                let lane = if forward { ctz(bits)/8 } else { 7-clz(bits)/8 };
                if ch < 128 || char_at(text, at+lane) == ch {
                    n -= step;
                    if n == 0 { return at+lane, 0; }
                }
                bits ^= (128 as u64) << (lane*8);
            }
        }
    }
    while a < b {
        if forward {
            let c, next = decode_char(text, a);
            if c == ch {
                n -= 1;
                if n == 0 { return a, 0; }
            }
            a = next;
        } else {
            b = prev_char(text, b);
            if b >= a && char_at(text, b) == ch {
                n += 1;
                if n == 0 { return b, 0; }
            }
        }
    }
    return -1, n;
}

// Forward searches include the character at pos. Backward searches
// start with the one immediately before pos.
fn find_nth_char(text: const u8[:], ch: i64, pos: i64, delta: i64) -> i64 {
    if pos < 0 || pos > text.len || ch < 0 || ch > 0x10ffff || delta == 0 { return -1; }
    let at, _ = scan_char(text, ch, if delta > 0 { pos } else { 0 }, if delta > 0 { text.len } else { pos }, delta);
    return at;
}

fn find_line_ending(text: const u8[:], pos: i64, delta: i64, inclusive: bool) -> i64 {
    if delta > 0 {
        var p = line_end(text, pos);
        var n = delta - 1;
        if p == pos || (!inclusive && p == next_grapheme(text, pos)) { n += 1; }
        while n > 0 && p < text.len {
            p = line_end(text, next_grapheme(text, p));
            n -= 1;
        }
        if p >= text.len { return -1; }
        if inclusive { return p; }
        return prev_grapheme(text, p);
    }
    var p = line_start(text, pos);
    var n = delta;
    if !inclusive && p < pos { n += 1; }
    while n < 0 && p > 0 {
        n += 1;
        if n == 0 && inclusive { return prev_grapheme(text, p); }
        p = line_start(text, p - 1);
    }
    if n < 0 || p == 0 { return -1; }
    return p;
}

fn indexed_line_ending(text: const u8[:], pos: i64, delta: i64, inclusive: bool, revision: i64) -> i64 {
    let lines = line_count(text, revision);
    if delta >= lines || delta <= -lines { return -1; }
    let row = line_number(text, pos, revision);
    var target = row+delta;
    if delta > 0 {
        if target >= lines { return -1; }
        let first = prev_grapheme(text, line_pos(text, row+1, revision));
        if first == pos || (!inclusive && first == next_grapheme(text, pos)) { target += 1; }
        if target >= lines { return -1; }
        let at = if target == row+1 { first } else { prev_grapheme(text, line_pos(text, target, revision)) };
        return if inclusive { at } else { prev_grapheme(text, at) };
    }
    if inclusive || (pos > 0 && text[pos-1] != '\n') { target += 1; }
    if target <= 0 { return -1; }
    let start = line_pos(text, target, revision);
    return if inclusive { prev_grapheme(text, start) } else { start };
}

// t and T must skip a target adjacent to the cursor, otherwise repeating
// the command would remain at the same position.
fn find_origin(text: const u8[:], pos: i64, delta: i64, inclusive: bool, aligned: bool) -> i64 {
    let start = if delta > 0 { next_grapheme(text, pos, aligned) } else { pos };
    if inclusive { return start; }
    return if delta > 0 { next_char(text, start) } else { prev_char(text, start) };
}

fn find_char(text: const u8[:], r: Range, ch: i64, delta: i64, inclusive: bool, extend: bool) -> Range {
    var one: Range[1] = [r];
    find_chars(text, one, ch, delta, inclusive, extend, -1, false);
    return one[0];
}

// Ranges are ordered. Move both ends of a counted search in the same
// direction, replacing only the matches lost between consecutive origins.
// A failed search is also final for all later origins in that direction.
fn find_chars(text: const u8[:], ranges: Range[:], ch: i64, delta: i64, inclusive: bool, extend: bool,
              revision: i64 = -1, aligned: bool = true) {
    if delta == 0 || ch < 0 || ch > 0x10ffff { return; }
    if ch == '\n' || ch == '\r' {
        let indexed = lines_indexed(text.len, revision);
        // Cursors on one line share a target unless they must skip
        // the adjacent line break. The grapheme before a line break
        // can require all of its preceding regional indicators.
        var line = LineCursor {};
        var skipped = false;
        var dest = -1;
        for &r in ranges {
            let pos = cursor(text, r, aligned);
            let changed = seek_line(text, line, pos, revision);
            let skip = if delta > 0 {
                pos == line.end || (!inclusive && next_grapheme(text, pos, aligned) == line.end)
            } else { inclusive || pos > line.start };
            if changed || skip != skipped || !aligned {
                dest = if indexed { indexed_line_ending(text, pos, delta, inclusive, revision) }
                       else { find_line_ending(text, pos, delta, inclusive) };
                skipped = skip;
            }
            if dest >= 0 {
                r = put_cursor(text, if extend { r } else { point(pos) }, dest, true, aligned);
            }
        }
        return;
    }
    let forward = delta > 0;
    var previous = -1;
    var hit = -1;
    var targets = GraphemeBoundaryCursor {};
    for i in ranges.len {
        let index = if forward { i } else { ranges.len-1-i };
        let r = ranges[index];
        let pos = cursor(text, r, aligned);
        let start = find_origin(text, pos, delta, inclusive, aligned);
        if previous < 0 || (if forward { start < previous } else { start > previous }) ||
            (hit >= 0 && (if forward { start > hit } else { start <= hit })) {
            hit = find_nth_char(text, ch, start, delta);
        } else if hit >= 0 && start != previous && delta != 1 && delta != -1 {
            let _, left = scan_char(text, ch, min(previous, start), max(previous, start), delta);
            if left != delta {
                hit = find_nth_char(text, ch, if forward { next_char(text, hit) } else { hit }, delta-left);
            }
        }
        previous = start;
        if hit < 0 { continue; }
        let dest = if inclusive { hit } else if forward { prev_char(text, hit) } else { next_char(text, hit) };
        let at, _ = boundary_bounds(text, targets, dest);
        ranges[index] = put_cursor(text, if extend { r } else { point(pos) }, at, true, aligned);
    }
}

const MAX_REVERSE_MATCHES = 4096;

// Reuse a forward scan when stepping backwards repeatedly through the
// same document and pattern. A ring bounds the number of retained hits.
root struct ReverseSearchCache {
    end: i64 = -1,
    size: i64 = 0,
    first: i64 = 0,
    capacity: i64 = 4096,
    hits: hxre::Hit[>..] = [],
}

fn clear_reverse(cache: ReverseSearchCache&) {
    cache.end = -1;
    cache.size = 0;
    cache.first = 0;
}

fn reverse_hit(cache: const ReverseSearchCache&, index: i64) -> hxre::Hit {
    if index < 0 || index >= cache.size { return hxre::Hit {}; }
    return cache.hits[(cache.first + index) % cache.capacity];
}

fn cache_hit(cache: ReverseSearchCache&, hit: hxre::Hit) {
    if cache.size == cache.capacity {
        cache.hits[cache.first] = hit;
        cache.first = (cache.first + 1) % cache.capacity;
        return;
    }
    let slot = (cache.first + cache.size) % cache.capacity;
    if slot == cache.hits.len { cache.hits.push(hit); }
    else { cache.hits[slot] = hit; }
    cache.size += 1;
}

// The largest size of a match if matches cannot overlap each other, or 0. That
// is so for one scalar, and for a literal unless one of its ends is also the
// other. All other patterns must preserve forward find_iter's alignment.
fn disjoint_width(p: const hxre::Program&) -> i64 {
    var scalars: i64[>..] = [];
    var flags = -1;
    var at = p.entry;
    while p.ops[at].kind != hxre::Kind.Accept {
        let op = p.ops[at];
        at = op.next;
        if op.kind == hxre::Kind.Save || op.kind == hxre::Kind.Look { continue; }
        if op.kind == hxre::Kind.Split { return 0; }
        if scalars.len > 0 && (op.kind != hxre::Kind.Literal || op.flags != flags) { return 0; }
        flags = if op.kind == hxre::Kind.Literal { op.flags } else { -1 };
        scalars.push(op.value);
    }
    if scalars.len == 0 { return 0; }
    // Links from each place to the longest start that also ends there.
    var links: i64[>..] = [0];
    var n = 0;
    for i in 1..scalars.len {
        while n > 0 && scalars[n] != scalars[i] { n = links[n-1]; }
        if scalars[n] == scalars[i] { n += 1; }
        links.push(n);
    }
    return if n == 0 { 4*scalars.len } else { 0 };
}

// A reverse search replays matches in forward order. Keep the window,
// seed and last complete hit while the matcher yields inside a long run.
enum ReversePhase { Start, Seed, Probe, Collect }
struct ReverseScan {
    phase: ReversePhase = ReversePhase.Start,
    span: i64 = 0, past: i64 = 0, width: i64 = 0,
    iter: hxre::Iter = hxre::Iter {},
    last: hxre::Hit = hxre::Hit {},
}

fn begin_window(state: ReverseScan&, end: i64, width: i64) {
    state.phase = ReversePhase.Probe;
    state.past = end;
    state.width = width;
    state.span = max(1024, 2*width);
}

// Locate the final matching window by expanding toward the beginning.
// A match starting one byte before a failed window can extend at most
// width-1 bytes into it. Retain that overlap for the next scan.
fn probe_window(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
                start: i64, end: i64, state: ReverseScan&, deadline: i64) -> bool {
    var first = start;
    while state.width > 0 && end-state.span > start {
        let at = max(start, floor_char(text, end-state.span));
        if state.iter.resume < 0 { state.iter = hxre::Iter { at:at, .. }; }
        let hit = hxre::scan_match(p, m, text, state.iter, state.past, false, deadline);
        if hit.start == -2 { return false; }
        if hit.start >= 0 { first = hit.start; break; }
        state.past = at+state.width-1;
        state.span *= 2;
    }
    state.iter = hxre::Iter { at:first, .. };
    state.phase = ReversePhase.Collect;
    true
}

fn reverse_window(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
                  start: i64, end: i64, width: i64) -> i64, i64 {
    var state = ReverseScan {};
    begin_window(state, end, width);
    let _ = probe_window(p, m, text, start, end, state, 0);
    return state.iter.at, state.past;
}

// A smaller end can truncate a greedy match or create an empty one.
// Replay the latest match ending before that boundary, falling back
// to the beginning if the seed cannot be reproduced. A wrapped suffix
// never populates the cache for searches from document start.
fn reverse_until(cache: ReverseSearchCache&, p: const hxre::Program&, m: hxre::Machine&,
                 text: const u8[:], start: i64, end: i64, wrapped: bool,
                 state: ReverseScan&, deadline: i64) -> hxre::Hit {
    if state.phase == ReversePhase.Start {
        if !wrapped && cache.end == end { return reverse_hit(cache, cache.size-1); }
        cache.capacity = clamp(cache.capacity, 2, MAX_REVERSE_MATCHES);
        if !wrapped && end < cache.end {
            while cache.size > 0 {
                let item = reverse_hit(cache, cache.size-1);
                cache.size--;
                if item.end <= end { state.last = item; break; }
            }
        }
        // Until collection completes a cancelled scan cannot be reused.
        cache.end = -1;
        let width = disjoint_width(p);
        if state.last.start >= 0 {
            if width > 0 {
                cache_hit(cache, state.last);
                cache.end = end;
                return state.last;
            }
            state.iter.at = state.last.start;
            state.past = end;
            state.phase = ReversePhase.Seed;
        } else {
            clear_reverse(cache);
            begin_window(state, end, width);
        }
    }
    if state.phase == ReversePhase.Seed {
        let hit = hxre::next_match(p, m, text, state.iter, end, false, deadline);
        if hit.start == -2 { return hit; }
        if hit.start == state.last.start && hit.end == state.last.end { cache_hit(cache, hit); }
        else {
            clear_reverse(cache);
            state.iter = hxre::Iter {};
            state.last = hxre::Hit {};
        }
        state.phase = ReversePhase.Collect;
    }
    if state.phase == ReversePhase.Probe && !probe_window(p, m, text, start, end, state, deadline) {
        return hxre::Hit { start:-2, .. };
    }
    var steps = 0;
    while state.iter.at <= state.past {
        let hit = hxre::next_match(p, m, text, state.iter, state.past, false, deadline);
        if hit.start == -2 { return hit; }
        if hit.start < 0 { break; }
        state.last = hit;
        if !wrapped { cache_hit(cache, hit); }
        if deadline > 0 {
            steps++;
            if steps == 256 {
                if clock_ns() >= deadline { return hxre::Hit { start:-2, .. }; }
                steps = 0;
            }
        }
    }
    if !wrapped { cache.end = end; }
    return state.last;
}

fn reverse_find(cache: ReverseSearchCache&, p: const hxre::Program&, m: hxre::Machine&,
                text: const u8[:], end: i64) -> hxre::Hit {
    var state = ReverseScan {};
    return reverse_until(cache, p, m, text, 0, end, false, state, 0);
}

fn last_match(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
              start: i64, end: i64) -> hxre::Hit {
    var it = hxre::Iter { at: start, .. };
    var last = hxre::Hit {};
    while it.at <= end {
        let hit = hxre::next_match(p, m, text, it, end, false);
        if hit.start < 0 { break; }
        last = hit;
    }
    return last;
}

fn compile_rope_regex(p: hxre::Program&, pattern: const u8[:], smart_case: bool,
                      crlf: bool, err: u8[>..]&) -> bool {
    // The prompt formats regex_cursor's BuildError. Keep the underlying
    // parser detail in p.error for users of the lower-level matcher.
    let before = err.len;
    if hxre::compile(p, pattern, smart_case, crlf, err) { return true; }
    err.pop_n(err.len-before);
    err.append(if p.size_error { "error building NFA" } else { "error parsing pattern 0" });
    return false;
}

fn compile_search(p: hxre::Program&, text: const u8[:], pattern: const u8[:],
                  smart_case: bool, err: u8[>..]&, line_ending: const u8[:] = "") -> bool {
    let crlf = if line_ending.len == 0 { auto_detect_line_ending(text) == "\r\n" }
               else { line_ending == "\r\n" };
    return compile_rope_regex(p, pattern, smart_case, crlf, err);
}

// Helix keeps the compiled expression and a bounded reverse-search ring
// across successive n / N commands. The active buffer revision and line
// index epoch disambiguate documents with the same length and query.
root struct CachedSearch {
    pattern: u8[>..] = [],
    revision: i64 = -1,
    epoch: i64 = -1,
    size: i64 = -1,
    crlf: bool = false,
    smart: bool = false,
    valid: bool = false,
}

var last_search = CachedSearch {};
var search_program = hxre::Program {};
var search_machine = hxre::Machine {};
var search_reverse = ReverseSearchCache {};
var search_generation = 0;
var search_wrapped = false;
var search_exhausted = false;

fn prepare_search(cache: CachedSearch&, text: const u8[:], pattern: const u8[:],
                  smart_case: bool, err: u8[>..]&, line_ending: const u8[:], revision: i64) -> bool {
    let crlf = if line_ending.len == 0 { auto_detect_line_ending(text) == "\r\n" }
               else { line_ending == "\r\n" };
    if !cache.valid || cache.smart != smart_case || cache.crlf != crlf || cache.pattern != pattern {
        cache.valid = compile_rope_regex(search_program, pattern, smart_case, crlf, err);
        if !cache.valid { return false; }
        cache.pattern.clear();
        cache.pattern.append(pattern);
        cache.smart = smart_case;
        cache.crlf = crlf;
        cache.revision = -1;
    }
    if revision < 0 || cache.revision != revision || cache.size != text.len || cache.epoch != line_epoch {
        clear_reverse(search_reverse);
        cache.revision = revision;
        cache.epoch = line_epoch;
        cache.size = text.len;
    }
    return true;
}

// A live prompt can validate the expression before pushing a jump and
// then search the saved selection directly. Reuse the prepared program
// only until the next call to prepare_query, search or regex_selections.
fn prepare_query(text: const u8[:], pattern: const u8[:], smart_case: bool, err: u8[>..]&,
                 line_ending: const u8[:] = "", revision: i64 = -1) -> bool {
    search_wrapped = false;
    search_exhausted = false;
    search_generation++;
    return prepare_search(last_search, text, pattern, smart_case, err, line_ending, revision);
}

// A counted reverse search frequently prepends one hit at a time.
// Keep the current cursor in ranges[0] for viewport updates and queue
// displaced ranges in reverse order. Flush before any other insertion.
fn finish_search(ranges: Range[>..]&, displaced: Range[>..]&) {
    if displaced.len == 0 { return; }
    let end = ranges.len;
    ranges.resize(end+displaced.len, Range {});
    if end > 1 { ranges[displaced.len+1..].move_from(ranges[1..end]); }
    for r, i in displaced { ranges[displaced.len-i] = r; }
    displaced.clear();
}

fn search_buffered(text: const u8[:], ranges: Range[>..]&, primary: i64&,
                   delta: i64, extend: bool, wrap: bool, displaced: Range[>..]&,
                   normalized: bool = true) -> bool {
    if !last_search.valid || ranges.len == 0 { return false; }
    return search_compiled(text, ranges, primary, delta, extend, wrap,
                           search_program, search_machine, search_reverse, displaced, normalized);
}

fn search_prepared(text: const u8[:], ranges: Range[>..]&, primary: i64&,
                   delta: i64, extend: bool, wrap: bool) -> bool {
    var displaced: Range[>..] = [];
    let moved = search_buffered(text, ranges, primary, delta, extend, wrap, displaced, false);
    finish_search(ranges, displaced);
    return moved;
}

fn search(text: const u8[:], ranges: Range[>..]&, primary: i64&, pattern: const u8[:],
          delta: i64, extend: bool, wrap: bool, smart_case: bool, err: u8[>..]&,
          line_ending: const u8[:] = "", revision: i64 = -1) -> bool {
    if ranges.len == 0 {
        search_wrapped = false;
        search_exhausted = false;
        return false;
    }
    if !prepare_query(text, pattern, smart_case, err, line_ending, revision) { return false; }
    return search_prepared(text, ranges, primary, delta, extend, wrap);
}

// An existing editor selection is already sorted, nonoverlapping and
// aligned. Inserting a hit can only change its immediate neighbors and
// any ranges it spans. Points at the same start overlap, even at EOF.
fn search_precedes(a: Range, b: Range) -> bool {
    return lo(a) < lo(b) && hi(a) <= lo(b);
}

fn place_search_hit(text: const u8[:], ranges: Range[>..]&, primary: i64&,
                    next: Range, extend: bool, displaced: Range[>..]&) {
    var hit = grapheme_aligned(text, min_width_1(text, next));
    if extend && search_precedes(hit, ranges[0]) {
        displaced.push(ranges[0]);
        ranges[0] = hit;
        primary = 0;
        return;
    }
    finish_search(ranges, displaced);
    if !extend {
        let i = primary;
        if (i == 0 || search_precedes(ranges[i-1], hit)) &&
           (i+1 == ranges.len || search_precedes(hit, ranges[i+1])) {
            ranges[i] = hit;
            return;
        }
        if i+1 < ranges.len { ranges[i..ranges.len-1].move_from(ranges[i+1..]); }
        ranges.pop_n(1);
    }
    if ranges.len == 0 || search_precedes(ranges[ranges.len-1], hit) {
        primary = ranges.len;
        ranges.push(hit);
        return;
    }
    var a = 0;
    var b = ranges.len;
    while a < b {
        let mid = (a+b)/2;
        if search_precedes(ranges[mid], hit) { a = mid+1; }
        else { b = mid; }
    }
    while b < ranges.len && overlaps(hit, ranges[b]) {
        hit = merge(hit, ranges[b]);
        b += 1;
    }
    let end = ranges.len;
    if b == a { ranges.push(hit); }
    if b != a+1 && b < end { ranges[a+1..a+1+end-b].move_from(ranges[b..end]); }
    if b > a+1 { ranges.pop_n(b-a-1); }
    ranges[a] = hit;
    primary = a;
}

struct MotionScan {
    direction: i64 = 0,
    origin: i64 = 0,
    wrap: bool = false,
    wrapped: bool = false,
    scan: ReverseScan = ReverseScan {},
}

fn begin_motion(text: const u8[:], r: Range, direction: i64, wrap: bool) -> MotionScan {
    let origin = if direction > 0 { ceil_grapheme(text, hi(r)) } else { floor_grapheme(text, lo(r)) };
    var state = MotionScan { direction:direction, origin:origin, wrap:wrap, .. };
    if direction > 0 { state.scan.iter.at = origin; }
    return state;
}

// Forward wrap retries the full document. Reverse wrap searches the
// suffix after the original cursor, preserving find_iter's alignment.
fn motion_hit(text: const u8[:], program: const hxre::Program&, machine: hxre::Machine&,
              cache: ReverseSearchCache&, state: MotionScan&, deadline: i64) -> hxre::Hit {
    loop {
        var hit = hxre::Hit {};
        if state.direction > 0 {
            hit = hxre::scan_match(program, machine, text, state.scan.iter, text.len, false, deadline);
        } else {
            let start = if state.wrapped { state.origin } else { 0 };
            let end = if state.wrapped { text.len } else { state.origin };
            hit = reverse_until(cache, program, machine, text, start, end, state.wrapped, state.scan, deadline);
        }
        if hit.start == -2 { return hit; }
        if hit.start >= 0 {
            if state.wrapped { search_wrapped = true; }
            return hit;
        }
        if !state.wrap || state.wrapped { search_exhausted = true; return hit; }
        clear_reverse(cache);
        state.wrapped = true;
        state.scan = ReverseScan {};
    }
}

fn accept_motion(text: const u8[:], ranges: Range[>..]&, primary: i64&, hit: hxre::Hit,
                 extend: bool, displaced: Range[>..]&, normalized: bool) {
    let r = ranges[primary];
    let next = with_direction(range(hit.start, hit.end), r.anchor <= r.head);
    if normalized {
        place_search_hit(text, ranges, primary, next, extend, displaced);
    } else {
        if extend {
            primary = ranges.len;
            ranges.push(next);
        } else { ranges[primary] = next; }
        normalize(ranges, primary);
        ensure_invariants(text, ranges, primary);
    }
}

fn search_compiled(text: const u8[:], ranges: Range[>..]&, primary: i64&,
                   delta: i64, extend: bool, wrap: bool, program: const hxre::Program&,
                   machine: hxre::Machine&, cache: ReverseSearchCache&,
                   displaced: Range[>..]&, normalized: bool) -> bool {
    let forward = delta > 0;
    var n = delta;
    var moved = false;
    while n != 0 {
        let r = ranges[primary];
        let length = ranges.len+displaced.len;
        var state = begin_motion(text, r, delta, wrap);
        let hit = motion_hit(text, program, machine, cache, state, 0);
        if hit.end <= 0 { break; }
        accept_motion(text, ranges, primary, hit, extend, displaced, normalized || moved);
        moved = true;
        if ranges.len+displaced.len == length && ranges[primary] == r { break; }
        n += if forward { -1 } else { 1 };
    }
    return moved;
}

enum RegexAction { Select, Split, Keep, Remove }

enum MatchProgress { Pending, Complete, Overflow }

// Keep only offsets across slices. Restart with a fresh state if the
// input, original selections, compiled pattern or machine change.
struct SelectionScan {
    action: RegexAction = RegexAction.Select,
    index: i64 = 0,
    segment: i64 = -1,
    emitted: i64 = 0,
    iter: hxre::Iter = hxre::Iter {},
}

// Anchors see the full document. A split can pause inside a delimiter
// match, so retain the previous delimiter's end separately from iter.at.
fn scan_selection_ranges<F>(text: const u8[:], ranges: const Range[:], state: SelectionScan&,
                            limit: i64, deadline_ns: i64) -> MatchProgress {
    let action = state.action;
    var steps = 0;
    while state.index < ranges.len {
        let r = ranges[state.index];
        let end = hi(r);
        if state.segment < 0 {
            if state.emitted >= limit && action != RegexAction.Select { return MatchProgress.Overflow; }
            state.segment = lo(r);
            state.iter = hxre::Iter { at:state.segment, .. };
        }
        // next_match checks the deadline while searching for one hit.
        // Check between hits as well, including many short source ranges.
        if deadline_ns > 0 {
            steps++;
            if steps == 256 {
                if clock_ns() >= deadline_ns { return MatchProgress.Pending; }
                steps = 0;
            }
        }
        if action == RegexAction.Split && lo(r) == end {
            F(r, state.index);
            state.emitted++;
        } else {
            let hit = hxre::next_match(search_program, search_machine, text, state.iter, end, false, deadline_ns);
            if hit.start == -2 { return MatchProgress.Pending; }
            if action == RegexAction.Keep || action == RegexAction.Remove {
                if (hit.start >= 0) != (action == RegexAction.Remove) {
                    F(r, state.index);
                    state.emitted++;
                }
            } else if hit.start >= 0 {
                if action == RegexAction.Split {
                    if state.emitted >= limit { return MatchProgress.Overflow; }
                    F(range(state.segment, hit.start), -1);
                    state.emitted++;
                    state.segment = hit.end;
                } else if hit.start != end || hit.end != end {
                    if state.emitted >= limit { return MatchProgress.Overflow; }
                    F(range(hit.start, hit.end), -1);
                    state.emitted++;
                }
                continue;
            } else if action == RegexAction.Split && state.segment < end {
                if state.emitted >= limit { return MatchProgress.Overflow; }
                F(range(state.segment, end), -1);
                state.emitted++;
            }
        }
        state.index++;
        state.segment = -1;
    }
    MatchProgress.Complete
}

fn scan_selections(text: const u8[:], ranges: const Range[:], result: Range[>..]&,
                   state: SelectionScan&, limit: i64, deadline_ns: i64 = 0) -> MatchProgress {
    scan_selection_ranges(text, ranges, state, limit, deadline_ns) { r, original => result.push(r); }
}

// Source is the immutable selection from the start of the prompt. Write
// directly into the editor's range array so large previews can reuse its
// storage. An empty result leaves the source selection and primary intact.
fn regex_prepared(text: const u8[:], source: const Range[:], ranges: Range[>..]&,
                  primary: i64&, action: RegexAction) -> bool {
    let matched, _ = regex_bounded(text, source, ranges, primary, action, text.len+source.len+1);
    return matched;
}

fn regex_bounded(text: const u8[:], source: const Range[:], ranges: Range[>..]&,
                 primary: i64&, action: RegexAction, limit: i64) -> bool, bool {
    if !last_search.valid { return false, false; }
    ranges.clear();
    var scan = SelectionScan { action:action, .. };
    let complete = scan_selections(text, source, ranges, scan, limit) == MatchProgress.Complete;
    if !complete || ranges.len == 0 {
        ranges.clear();
        ranges.append(source);
        return false, !complete;
    }
    primary = 0;
    normalize(ranges, primary);
    ensure_invariants(text, ranges, primary);
    return true, false;
}

fn regex_selections(text: const u8[:], ranges: Range[>..]&, primary: i64&, pattern: const u8[:],
                    action: RegexAction, smart_case: bool, err: u8[>..]&, line_ending: const u8[:] = "") -> bool {
    if !prepare_query(text, pattern, smart_case, err, line_ending) { return false; }
    var result: Range[>..] = [];
    if !regex_prepared(text, ranges, result, primary, action) { return false; }
    ranges.clear();
    ranges.append(result);
    return true;
}

fn select_on_matches(text: const u8[:], ranges: Range[>..]&, primary: i64&, pattern: const u8[:],
                     smart_case: bool, err: u8[>..]&, line_ending: const u8[:] = "") -> bool {
    return regex_selections(text, ranges, primary, pattern, RegexAction.Select, smart_case, err, line_ending);
}

fn split_on_matches(text: const u8[:], ranges: Range[>..]&, primary: i64&, pattern: const u8[:],
                    smart_case: bool, err: u8[>..]&, line_ending: const u8[:] = "") -> bool {
    return regex_selections(text, ranges, primary, pattern, RegexAction.Split, smart_case, err, line_ending);
}

fn keep_or_remove_matches(text: const u8[:], ranges: Range[>..]&, primary: i64&, pattern: const u8[:],
                          remove: bool, smart_case: bool, err: u8[>..]&, line_ending: const u8[:] = "") -> bool {
    let action = if remove { RegexAction.Remove } else { RegexAction.Keep };
    return regex_selections(text, ranges, primary, pattern, action, smart_case, err, line_ending);
}

const REGEX_SPECIAL: const u8[:] = "\\.+*?()|[]{}^$#&-~";

fn escape_pattern(text: const u8[:], out: u8[>..]&) {
    var from = 0;
    for ch, i in text {
        if !contains(REGEX_SPECIAL, ch) { continue; }
        out.append(text[from..i]);
        out.push('\\');
        from = i;
    }
    out.append(text[from..]);
}

fn escaped_fits(text: const u8[:], available: i64) -> bool {
    if text.len*2 <= available { return true; }
    var extra = available-text.len;
    if extra < 0 { return false; }
    for ch in text {
        if !contains(REGEX_SPECIAL, ch) { continue; }
        if extra == 0 { return false; }
        extra -= 1;
    }
    return true;
}

fn search_selection_pattern(text: const u8[:], ranges: const Range[:],
                            detect_boundaries: bool, out: u8[>..]&) {
    let _ = selection_pattern_bounded(text, ranges, detect_boundaries, out, 0x7fffffffffffffff);
}

fn selection_pattern_bounded(text: const u8[:], ranges: const Range[:],
                             detect_boundaries: bool, out: u8[>..]&, limit: i64) -> bool {
    // Each occupied slot holds a range index and the four possible
    // word-boundary combinations for that fragment. Key by the original
    // text, preserving the first occurrence of each escaped alternative.
    // Even at half load this index fits in the same budget as the ranges.
    var pieces: i64[>..] = [];
    if ranges.len > 1 {
        var size = 4;
        while size < 2*ranges.len { size *= 2; }
        pieces.resize(size, 0);
    }
    let base = out.len;
    var emitted = false;
    for r, i in ranges {
        let start = lo(r);
        let end = hi(r);
        let prefix = detect_boundaries && !char_is_word(char_before(text, start)) && char_is_word(char_at(text, start));
        let suffix = detect_boundaries && end < text.len && char_is_word(char_before(text, end)) &&
                     !char_is_word(char_at(text, end));
        let piece = text[start..end];
        if pieces.len > 0 {
            var variant = if prefix { 1 } else { 0 };
            if suffix { variant += if start == end { 1 } else { 2 }; }
            let flag = 1 << variant;
            let mask = pieces.len-1;
            var slot = (hash(piece) & (mask as u64)) as i64;
            while pieces[slot] != 0 && fragment(text, ranges[pieces[slot] >> 4]) != piece {
                slot = (slot+1)&mask;
            }
            if (pieces[slot] & flag) != 0 { continue; }
            if pieces[slot] == 0 { pieces[slot] = i << 4; }
            pieces[slot] |= flag;
        }
        var space = limit-out.len;
        if emitted { space -= 1; }
        if prefix { space -= 2; }
        if suffix { space -= 2; }
        if !escaped_fits(piece, space) {
            out.pop_n(out.len-base);
            return false;
        }
        if emitted { out.push('|'); }
        emitted = true;
        if prefix { out.append("\\b"); }
        escape_pattern(piece, out);
        if suffix { out.append("\\b"); }
    }
    return true;
}

fn append_capture(p: const hxre::Program&, m: const hxre::Machine&, text: const u8[:],
                  hit: hxre::Hit, name: const u8[:], out: u8[>..]&) {
    var index = 0;
    for c in name {
        if c < '0' || c > '9' {
            index = hxre::name_index(p, name);
            break;
        }
        if index > p.groups.len { return; }
        index = index * 10 + (c - '0');
    }
    if index == 0 { out.append(text[hit.start..hit.end]); }
    else if index > 0 && index < p.groups.len {
        let a = m.slots[2*index];
        let b = m.slots[2*index+1];
        if a >= 0 && b >= a { out.append(text[a..b]); }
    }
}

fn append_replacement(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
                      hit: hxre::Hit, replacement: const u8[:], out: u8[>..]&) {
    if p.groups.len > 1 { hxre::capture_slots(m, hit.trail, p.groups.len); }
    var i = 0;
    while i < replacement.len {
        let c = replacement[i];
        i += 1;
        if c == '\\' && i < replacement.len {
            let next = replacement[i];
            i += 1;
            if next >= '0' && next <= '9' { append_capture(p, m, text, hit, replacement[i-1..i], out); }
            else if next == 'n' { out.push('\n'); }
            else if next == 'r' { out.push('\r'); }
            else if next == 't' { out.push('\t'); }
            else { out.push(next); }
        } else if c == '$' && i < replacement.len {
            if replacement[i] == '$' { out.push('$'); i += 1; continue; }
            let braced = replacement[i] == '{';
            if braced { i += 1; }
            let start = i;
            if braced {
                while i < replacement.len && replacement[i] != '}' { i += 1; }
            } else {
                while i < replacement.len && (ascii::is_alnum(replacement[i]) || replacement[i] == '_') { i += 1; }
            }
            if i == start || (braced && i == replacement.len) {
                out.push('$');
                i = if braced { start - 1 } else { start };
                continue;
            }
            append_capture(p, m, text, hit, replacement[start..i], out);
            if braced { i += 1; }
        } else { out.push(c); }
    }
}

fn substitute(text: const u8[:], pattern: const u8[:], replacement: const u8[:],
              global: bool, smart_case: bool, out: u8[>..]&, err: u8[>..]&, line_ending: const u8[:] = "") -> i64 {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    if !compile_search(p, text, pattern, smart_case, err, line_ending) { return -1; }
    var it = hxre::Iter {};
    var copied = 0;
    var count = 0;
    while it.at <= text.len {
        let hit = hxre::next_match(p, m, text, it, text.len, p.groups.len > 1);
        if hit.start < 0 { break; }
        out.append(text[copied..hit.start]);
        append_replacement(p, m, text, hit, replacement, out);
        copied = hit.end;
        count += 1;
        if !global { break; }
    }
    out.append(text[copied..]);
    return count;
}
