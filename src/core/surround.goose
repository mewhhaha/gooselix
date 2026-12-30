// Port of the plain-text surround operations from helix-core/src/surround.rs.
namespace hx;

import std;
import dictionary;
import core.chars;
import core.graphemes;
import core.match_brackets;
import core.search;
import core.selection;

fn find_nth_pair_side(text: const u8[:], open: i64, close: i64, pos: i64,
                      count: i64, forward: bool) -> i64 {
    if pos < 0 || pos >= text.len { return -1; }
    let target = if forward { close } else { open };
    let other = if forward { open } else { close };
    if char_at(text, pos) == target { return pos; }
    var p = pos;
    var n = max(1, count);
    var depth = 0;
    while true {
        if !forward && p == 0 { return -1; }
        p = if forward { next_char(text, p) } else { prev_char(text, p) };
        if p >= text.len { return -1; }
        let c = char_at(text, p);
        if c == other { depth += 1; }
        else if c == target {
            if depth == 0 {
                n -= 1;
                if n == 0 { return p; }
            } else { depth -= 1; }
        }
    }
    return -1;
}

// Ignore inner pairs that open after the beginning of the selection. The
// candidate must enclose the complete range, not just its block cursor.
fn find_closest_pairs(text: const u8[:], r: Range, count: i64) -> i64, i64 {
    var stack: i64[>..] = [];
    var p = lo(r);
    var n = count;
    let last = prev_char(text, hi(r));
    while p < text.len {
        let c, q = decode_char(text, p);
        let open, close = get_pair(c);
        if open != close {
            if c == open { stack.push(open); }
            else if stack.len > 0 && stack[stack.len - 1] == open { let _ = stack.pop(); }
            else {
                // Helix initializes close_pos to start.saturating_sub(1)
                // and increments it before checking each character. At
                // byte zero this matters for mismatched nested pairs.
                let right = if lo(r) == 0 { q } else { p };
                let left = find_nth_pair_side(text, open, close, right, 1, false);
                if left >= 0 && left <= next_char(text, lo(r)) && right >= last {
                    n -= 1;
                    if n <= 0 { return left, right; }
                }
            }
        }
        p = q;
    }
    return -1, -1;
}

// Return the byte positions of the opening and closing delimiters. A
// negative ch requests the closest pair, and (-1, -1) indicates failure.
fn find_pairs(text: const u8[:], r: Range, ch: i64, count: i64) -> i64, i64 {
    if ch < 0 { return find_closest_pairs(text, r, count); }
    if next_char(text,0) == text.len || hi(r) >= text.len { return -1, -1; }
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

// Collect complete pairs atomically. Duplicate delimiter positions would
// cause two cursor edits to change the same byte.
fn get_surround_pos(text: const u8[:], ranges: const Range[:], ch: i64,
                    count: i64, positions: i64[>..]&) -> bool {
    var result: i64[>..] = [];
    var seen = dictionary<i64,bool> {};
    for r in ranges {
        let a, b = find_pairs(text, r, ch, count);
        if a < 0 || b < 0 || !seen.insert(a,true) || !seen.insert(b,true) { return false; }
        result.push(a);
        result.push(b);
    }
    positions.append(result);
    return true;
}
