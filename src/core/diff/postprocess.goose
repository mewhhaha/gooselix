// Hunk placement in helix-core and helix-vcs uses imara-diff 0.2.0.
// Goose adaptation of postprocess.rs and slider_heuristic.rs by Pascal Kuthe
// (Apache-2.0, see LICENSE-APACHE). The two passes share a single pair
// of line masks. No editor text or interned line IDs are modified.
namespace diff;

import std;

let BLANK = 255;

fn indentation(text: const u8[:], offsets: const i64[:], line: i64) -> i64 {
    if line < 0 || line + 1 >= offsets.len { return BLANK; }
    var n = 0;
    for c in text[offsets[line]..offsets[line + 1]] {
        if c == ' ' { n++; }
        else if c == '\t' { n += 4 - n % 4; }
        else if c != '\n' && c != '\r' && c != 12 { return n; }
        if n >= 200 { return n; }
    }
    BLANK
}

// Count neighboring blank lines and measure the first nonblank line.
// imara-diff stores the count in a byte and defaults to the split's
// index when no such line was found, in either scan direction.
fn neighbor(text: const u8[:], offsets: const i64[:], line: i64,
            direction: i64) -> i64, i64 {
    if direction > 0 && line + 1 == offsets.len { return BLANK, 0; }
    var at = line + direction;
    for i in 21 {
        if at < 0 || at + 1 >= offsets.len { return BLANK, line & 255; }
        if i == 20 { return 0, i; }
        let indent = indentation(text, offsets, at);
        if indent != BLANK { return indent, i; }
        at += direction;
    }
    return BLANK, 0;
}

fn split_score(text: const u8[:], offsets: const i64[:], line: i64) -> i64, i64 {
    let prev, above = neighbor(text, offsets, line, -1);
    let next, below = neighbor(text, offsets, line, 1);
    let current = indentation(text, offsets, line);
    let following = if current == BLANK { below + 1 } else { 0 };
    let blanks = above + following;
    var penalty = -30 * blanks + 6 * following;
    if prev == BLANK && above == 0 { penalty++; }
    if next == BLANK && below == 0 { penalty += 21; }
    let indent = if current == BLANK { next } else { current };
    if indent == BLANK { return -1, penalty; }
    if prev != BLANK {
        if indent > prev { penalty += if blanks > 0 { 10 } else { -4 }; }
        else if indent < prev {
            penalty += if blanks > 0 { 17 } else if next <= indent { 23 } else { 24 };
        }
    }
    return indent, penalty;
}

fn choose_split(text: const u8[:], offsets: const i64[:], start: i64, end: i64,
                earliest: i64) -> i64 {
    let width = end - start;
    var best = max(earliest, max(start - 1, end - 100));
    var level = 0;
    var cost = 0;
    for pos in best..end + 1 {
        let a, top = split_score(text, offsets, pos - width);
        let b, bottom = split_score(text, offsets, pos);
        let weight = if a + b > level { 60 } else if a + b < level { -60 } else { 0 };
        if pos == best || weight + top + bottom <= cost {
            best = pos;
            level = a + b;
            cost = top + bottom;
        }
    }
    best
}

fn run_end(mask: const bool[:], pos: i64) -> i64 {
    var end = pos;
    while end < mask.len && mask[end] { end++; }
    end
}

fn run_start(mask: const bool[:], pos: i64) -> i64 {
    var start = pos;
    while start > 0 && mask[start - 1] { start--; }
    start
}

struct Slider {
    start: i64, end: i64,
    opposite_start: i64, opposite_end: i64,
}

fn earlier(h: Slider&, text: const u8[:], offsets: const i64[:], changed: bool[:], other: const bool[:]) -> bool {
    if h.start == 0 || text[offsets[h.start - 1]..offsets[h.start]] != text[offsets[h.end - 1]..offsets[h.end]] { return false; }
    h.end--;
    changed[h.start - 1] = true;
    changed[h.end] = false;
    h.start = run_start(changed, h.start - 1);
    h.opposite_end = h.opposite_start - 1;
    h.opposite_start = run_start(other, h.opposite_end);
    true
}

fn later(h: Slider&, text: const u8[:], offsets: const i64[:], changed: bool[:], other: const bool[:]) -> bool {
    if h.end + 1 == offsets.len || text[offsets[h.start]..offsets[h.start + 1]] != text[offsets[h.end]..offsets[h.end + 1]] { return false; }
    changed[h.start] = false;
    changed[h.end] = true;
    h.start++;
    h.end = run_end(changed, h.end + 1);
    h.opposite_start = h.opposite_end + 1;
    h.opposite_end = run_end(other, h.opposite_start);
    true
}

fn slide(text: const u8[:], offsets: const i64[:],
         changed: bool[:], other: const bool[:]) {
    var i = 0;
    var j = 0;
    while i < changed.len {
        if !changed[i] {
            j = run_end(other, j) + 1;
            i++;
            continue;
        }
        var h = Slider { i, run_end(changed, i), j, run_end(other, j) };
        var first = h.end;
        var replacement = false;
        // A slide can absorb a neighbor. Repeat until the extent is stable,
        // preferring one replacement over separate deletions and insertions.
        while true {
            while earlier(h, text, offsets, changed, other) {}
            first = h.end;
            replacement = h.opposite_start != h.opposite_end;
            let size = h.end - h.start;
            while later(h, text, offsets, changed, other) {
                if h.opposite_start != h.opposite_end { replacement = true; }
            }
            if size == h.end - h.start { break; }
        }
        if first < h.end {
            let target = if replacement { first } else { choose_split(text, offsets, h.start, h.end, first) };
            while h.end > target && (!replacement || h.opposite_start == h.opposite_end) {
                if !earlier(h, text, offsets, changed, other) { break; }
            }
        }
        i = h.end;
        j = h.opposite_end;
    }
}
