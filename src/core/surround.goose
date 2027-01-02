// Port of the plain-text surround operations from helix-core/src/surround.rs.
namespace hx;

import std;
import dictionary;
import binary;
import stdx.byte_lanes;
import core.chars;
import core.graphemes;
import core.match_brackets;
import core.search;
import core.search.matcher;
import core.search.size;
import core.selection;

// Scan the next delimiter, skipping eight bytes at a time when no
// leading UTF-8 byte is present. For symmetric pairs reuse find_nth_char's
// scalar scan, including its handling of a replacement character.
fn pair_mark(text: const u8[:], start: i64, end: i64, a: i64, b: i64, forward: bool) -> i64 {
    if a == b {
        let found, _ = scan_char(text, a, start, end, if forward { 1 } else { -1 });
        return found;
    }
    let left = hxre::leading_byte(a);
    let right = hxre::leading_byte(b);
    let x = (left as u64)*0x0101010101010101;
    let y = (right as u64)*0x0101010101010101;
    var from = start;
    var past = end;
    while from+8 <= past {
        let at = if forward { from } else { past-8 };
        let word = binary::u64le(text, at);
        var bits = lanes::zero(word^x) | lanes::zero(word^y);
        while bits != 0 {
            let lane = if forward { ctz(bits)/8 } else { 7-clz(bits)/8 };
            let ch = char_at(text, at+lane);
            if ch == a || ch == b { return at+lane; }
            bits ^= (128 as u64) << (lane*8);
        }
        if forward { from += 8; } else { past -= 8; }
    }
    while from < past {
        let at = if forward { from } else { past-1 };
        if text[at] == left || text[at] == right {
            let ch = char_at(text, at);
            if ch == a || ch == b { return at; }
        }
        if forward { from += 1; } else { past -= 1; }
    }
    return -1;
}

fn pair_side_from(text: const u8[:], target: i64, other: i64, start: i64,
                  count: i64, forward: bool) -> i64 {
    if count > text.len { return -1; }
    var from = if forward { start } else { 0 };
    var past = if forward { text.len } else { start };
    var needed = max(1, count);
    while from < past {
        let at = pair_mark(text, from, past, target, other, forward);
        if at < 0 { break; }
        if char_at(text, at) == target {
            needed -= 1;
            if needed == 0 { return at; }
        } else { needed += 1; }
        if forward { from = next_char(text, at); } else { past = at; }
    }
    return -1;
}

fn find_nth_pair_side(text: const u8[:], open: i64, close: i64, pos: i64,
                      count: i64, forward: bool) -> i64 {
    if pos < 0 || pos >= text.len { return -1; }
    let target = if forward { close } else { open };
    let other = if forward { open } else { close };
    if char_at(text, pos) == target { return pos; }
    return pair_side_from(text, target, other, if forward { next_char(text, pos) } else { pos }, count, forward);
}

// The mixed-bracket stack decides which closers Helix will consider.
// Its backward search then pairs each type independently, even on a
// mismatched input. Track those independent depths as we advance. Only
// openings at the first two positions can qualify inside the scan.
struct OpeningScan {
    depth: i64 = 0,
    early: i64[2] = [-1;2],
    skipped: i64 = 0,
    prior: i64,
}

fn closest_from(text: const u8[:], r: Range, count: i64) -> i64, i64, i64 {
    let origin = lo(r);
    let second = next_char(text, origin);
    let last = prev_char(text, hi(r));
    var openings = [OpeningScan { prior: origin, .. };9];
    var stack: u8[>..] = [];
    var p = origin;
    var first = text.len;
    var n = count;
    while p < text.len {
        let c, q = decode_char(text, p);
        let kind = bracket_index(c);
        if kind >= 0 {
            first = min(first, p);
            let open = OPEN_BRACKETS[kind];
            let state .= openings[kind];
            let depth = state.depth;
            if c == open {
                if depth < 2 { state.early[depth] = if p <= second { p } else { -1 }; }
                state.depth += 1;
                stack.push(kind as u8);
            } else {
                if depth == 0 { state.skipped += 1; } else { state.depth -= 1; }
                if stack.len > 0 && stack[stack.len-1] == kind { let _ = stack.pop(); }
                else {
                    // Rust increments pos.saturating_sub(1) before each
                    // test, so at zero the backward search includes c.
                    let right = if origin == 0 { q } else { p };
                    var left = -1;
                    if right >= last && right < text.len {
                        if origin == 0 {
                            if char_at(text, right) == open { left = right; }
                            else if state.depth > 0 && state.depth <= 2 { left = state.early[state.depth-1]; }
                        } else if depth > 0 {
                            if depth <= 2 { left = state.early[depth-1]; }
                        } else if state.prior > 0 {
                            // Continue just before the last opening found.
                            // Each type traverses the prefix at most once.
                            left = pair_side_from(text, open, c, state.prior, state.skipped, false);
                            state.prior = left;
                            state.skipped = 0;
                        }
                    }
                    if left >= 0 && left <= second {
                        n -= 1;
                        if n <= 0 { return left, right, first; }
                    }
                }
            }
        }
        p = q;
    }
    return -1, -1, first;
}

fn find_closest_pairs(text: const u8[:], r: Range, count: i64) -> i64, i64 {
    let a, b, _ = closest_from(text, r, count);
    return a, b;
}

struct PairFrame { pos: i64, kind: i64, first: i64 = -1 }

// Advance a shared stack to a cursor boundary. Track the shallowest
// depth reached while crossing a selection. Only openings still present
// at that depth can enclose the complete range.
fn cross_pairs(text: const u8[:], at: i64&, past: i64, depth: i64&, stack: PairFrame[>..]&,
               next: const i64[:], answers: Range[:]) -> bool {
    while at < past {
        let c, q = decode_char(text, at);
        let kind = bracket_index(c);
        if kind >= 0 {
            if c == OPEN_BRACKETS[kind] {
                if stack.len >= 131072 { return false; }
                stack.push(PairFrame { pos: at, kind: kind, .. });
            } else {
                if stack.len == 0 || stack[stack.len-1].kind != kind { return false; }
                let frame = stack.pop();
                var i = frame.first;
                while i >= 0 {
                    answers[i] = range(frame.pos, at);
                    i = next[i];
                }
                if stack.len < depth { depth = stack.len; }
            }
        }
        at = q;
    }
    true
}

// On heavily overlapping searches, a single stack can resolve all
// cursors at the matching closer. Discard these tentative results if
// delimiters cross or the stack would exceed 131,072 entries, and use
// Helix's individual mixed-bracket search in that case.
fn nested_pairs(text: const u8[:], ranges: const Range[:], count: i64, pairs: Range[>..]&) -> bool {
    var stack: PairFrame[>..] = [];
    var answers: Range[>..] = [];
    var next: i64[>..] = [];
    next.resize(ranges.len, -1);
    answers.resize(ranges.len, point(-1));
    var at = 0;
    var depth = 0;
    for r, i in ranges {
        if at > lo(r) || !cross_pairs(text, at, lo(r), depth, stack, next, answers) { return false; }
        depth = stack.len;
        let last = max(lo(r), prev_char(text, hi(r)));
        if !cross_pairs(text, at, last, depth, stack, next, answers) { return false; }
        if depth >= count {
            next[i] = stack[depth-count].first;
            stack[depth-count].first = i;
        }
    }
    if !cross_pairs(text, at, text.len, depth, stack, next, answers) { return false; }
    pairs.append(answers);
    return true;
}

// All cursors wholly within the same delimiter-free span see the same
// enclosing pairs. Keep the special case at byte zero separate.
fn closest_pairs(text: const u8[:], ranges: const Range[:], count: i64, pairs: Range[>..]&) {
    var past = -1;
    var saved = point(-1);
    var visited = 0;
    var tried = false;
    for r, i in ranges {
        let pos = lo(r);
        if hi(r) > past || next_char(text, pos) >= past {
            if !tried && visited >= text.len && ranges.len-i >= 8 {
                tried = true;
                if nested_pairs(text, ranges[i..], max(1, count), pairs) { return; }
            }
            let a, b, first = closest_from(text, r, count);
            visited += (if b >= 0 { b } else { text.len })-pos;
            saved = range(a, b);
            past = if pos > 0 && hi(r) <= first && next_char(text, pos) < first { first } else { -1 };
        }
        pairs.push(saved);
    }
}

// Return the byte positions of the opening and closing delimiters. A
// negative ch requests the closest pair, and (-1, -1) indicates failure.
fn find_pairs(text: const u8[:], r: Range, ch: i64, count: i64) -> i64, i64 {
    if ch < 0 { return find_closest_pairs(text, r, count); }
    if next_char(text, 0) == text.len || hi(r) >= text.len { return -1, -1; }
    let open, close = get_pair(ch);
    let p = cursor(text, r);
    var left = -1;
    var right = -1;
    if open == close {
        if char_at(text, p) == open { return -1, -1; }
        left = find_nth_char(text, open, p, -count);
        right = find_nth_char(text, close, p, count);
    } else {
        left = find_nth_pair_side(text, open, close, p, count, false);
        right = find_nth_pair_side(text, open, close, p, count, true);
    }
    if left < 0 || right < 0 { return -1, -1; }
    return left, right;
}

struct PairCursor { pos: i64, index: i64, next: i64 = -1 }

// Each cursor wants the next crossing a fixed number of nesting levels
// below its origin. Keep a linked list of requests at each target depth.
// With symmetric delimiters each occurrence simply drops one level.
fn collect_side(text: const u8[:], cursors: PairCursor[:], pairs: Range[:], target: i64,
                other: i64, count: i64, forward: bool) {
    var heads = dictionary<i64, i64> {};
    var active = 0;
    var depth = 0;
    var index = if forward { 0 } else { cursors.len-1 };
    var origin = cursors[index].pos;
    var at = origin;
    while at >= 0 {
        let ch = char_at(text, at);
        if ch == target {
            depth -= 1;
            if active > 0 && heads.contains(depth) {
                let first .= heads.get_or_insert(depth, -1);
                var current = first;
                first = -1;
                while current >= 0 {
                    let request = cursors[current];
                    if forward { pairs[request.index].head = at; }
                    else { pairs[request.index].anchor = at; }
                    active -= 1;
                    current = request.next;
                }
            }
        } else if ch == other { depth += 1; }
        while at == origin {
            if ch == target {
                if forward { pairs[cursors[index].index].head = at; }
                else { pairs[cursors[index].index].anchor = at; }
            } else {
                let first .= heads.get_or_insert(depth-count, -1);
                cursors[index].next = first;
                first = index;
                active += 1;
            }
            index += if forward { 1 } else { -1 };
            origin = if index < 0 || index >= cursors.len { -1 } else { cursors[index].pos };
        }
        if active == 0 {
            depth = 0;
            at = origin;
        } else {
            let from = if forward { next_char(text, at) } else { max(0, origin) };
            let past = if !forward { at } else if origin < 0 { text.len } else { origin };
            at = pair_mark(text, from, past, target, other, forward);
            if at < 0 { at = origin; }
        }
    }
}

fn plain_pairs(text: const u8[:], ranges: const Range[:], ch: i64, count: i64, pairs: Range[>..]&) {
    pairs.clear();
    if ch < 0 { closest_pairs(text, ranges, count, pairs); return; }
    if ranges.len <= 1 {
        for r in ranges {
            let a, b = find_pairs(text, r, ch, count);
            pairs.push(range(a, b));
        }
        return;
    }
    pairs.resize(ranges.len, point(-1));
    if count > text.len || next_char(text, 0) == text.len { return; }
    let open, close = get_pair(ch);
    var cursors: PairCursor[>..] = [];
    for r, i in ranges {
        if hi(r) >= text.len { continue; }
        let pos = cursor(text, r, true);
        if open == close && (count == 0 || char_at(text, pos) == open) { continue; }
        cursors.push(PairCursor { pos: pos, index: i, .. });
    }
    if cursors.len == 0 { return; }
    collect_side(text, cursors, pairs, open, close, max(1, count), false);
    collect_side(text, cursors, pairs, close, open, max(1, count), true);
    for &pair in pairs {
        if pair.anchor < 0 || pair.head < 0 { pair = point(-1); }
    }
}

// Collect complete pairs atomically. Duplicate delimiter positions would
// cause two cursor edits to change the same byte.
fn get_surround_pos(text: const u8[:], ranges: const Range[:], ch: i64,
                    count: i64, positions: i64[>..]&) -> bool {
    var result: i64[>..] = [];
    var seen = dictionary<i64, bool> {};
    var pairs: Range[>..] = [];
    plain_pairs(text, ranges, ch, count, pairs);
    for pair in pairs {
        let a = pair.anchor;
        let b = pair.head;
        if a < 0 || b < 0 || !seen.insert(a, true) || !seen.insert(b, true) { return false; }
        result.push(a);
        result.push(b);
    }
    positions.append(result);
    return true;
}
