// Port of helix-core/src/selection.rs. Each directed range is a pair of
// gaps. The selected text spans [lo, hi), with the block cursor one
// grapheme inward from the moving endpoint (head).
namespace hx;

import std;
import core.graphemes;
import core.line_ending;

struct Range {
    anchor: i64 = 0,
    head: i64 = 0,
    old_col: i64 = -1,
    old_row: i64 = 0,
}

fn range(anchor: i64, head: i64) -> Range { Range { anchor: anchor, head: head, .. } }
fn point(pos: i64) -> Range { range(pos, pos) }
fn lo(r: Range) -> i64 { min(r.anchor, r.head) }
fn hi(r: Range) -> i64 { max(r.anchor, r.head) }
fn flip(r: Range) -> Range {
    Range { anchor: r.head, head: r.anchor, old_col: r.old_col, old_row: r.old_row }
}

fn with_direction(r: Range, forward: bool) -> Range {
    if (r.head >= r.anchor) == forward { r } else { flip(r) }
}

fn fragment(text: const u8[:], r: Range) -> const u8[:] { text[lo(r)..hi(r)] }

fn overlaps(a: Range, b: Range) -> bool {
    lo(a) == lo(b) || (hi(a) > lo(b) && hi(b) > lo(a))
}

fn contains_range(a: Range, b: Range) -> bool { lo(a) <= lo(b) && hi(a) >= hi(b) }

// Selection::contains uses helix_stdx::is_subset::<true> over normalized
// ranges. A point on a nonempty range's exclusive end belongs to the next
// range, while two empty ranges at the same position contain one another.
fn contains_selection(outer: const Range[:], inner: const Range[:]) -> bool {
    var i = 0;
    for r in inner {
        while i < outer.len && hi(outer[i]) <= lo(r) && lo(outer[i]) != lo(r) { i += 1; }
        if i >= outer.len || !contains_range(outer[i],r) { return false; }
    }
    return true;
}
fn contains_pos(r: Range, pos: i64) -> bool { lo(r) <= pos && pos < hi(r) }

fn extend_range(r: Range, start: i64, end: i64) -> Range {
    with_direction(range(min(lo(r), start), max(hi(r), end)), r.anchor <= r.head)
}

// Merging ranges with opposite orientations produces a forward range.
fn merge(a: Range, b: Range) -> Range {
    with_direction(range(min(lo(a), lo(b)), max(hi(a), hi(b))), a.head >= a.anchor || b.head >= b.anchor)
}

fn line_range(text: const u8[:], r: Range, revision: i64 = -1) -> i64, i64 {
    let start = lo(r);
    // A grapheme cannot cross LF. The final included byte is on
    // the same line as the preceding grapheme, including for CRLF.
    let end = max(start, hi(r)-1);
    let row = line_number(text,start,revision);
    if end == start { return row,row; }
    if lines_indexed(text.len,revision) { return row,line_number(text,end,revision); }
    return row, row + line_number(text[start..end], end - start);
}

fn grapheme_aligned(text: const u8[:], r: Range) -> Range {
    let start = floor_grapheme(text, lo(r));
    let end = if r.anchor == r.head { start } else { ceil_grapheme(text, hi(r)) };
    var result = with_direction(range(start, end), r.head >= r.anchor);
    if result.anchor == r.anchor {
        result.old_col = r.old_col;
        result.old_row = r.old_row;
    }
    return result;
}

fn min_width_1(text: const u8[:], r: Range) -> Range {
    var result = r;
    if r.anchor == r.head { result.head = next_grapheme(text, r.head); }
    return result;
}

// Set aligned only for selections that already passed ensure_invariants.
fn cursor(text: const u8[:], r: Range, aligned: bool = false) -> i64 {
    if r.head > r.anchor { return prev_grapheme(text,r.head,aligned); }
    return clamp(r.head, 0, text.len);
}

fn is_single_grapheme(text: const u8[:], r: Range, aligned: bool = false) -> bool {
    r.anchor != r.head && next_grapheme(text,lo(r),aligned) == hi(r)
}

fn put_cursor(text: const u8[:], r: Range, pos: i64, extend: bool, aligned: bool = false) -> Range {
    let p = clamp(pos, 0, text.len);
    if !extend { return point(p); }
    // When the cursor crosses the anchor, preserve the original anchor
    // grapheme by switching the anchor to its opposite edge.
    var anchor = r.anchor;
    if r.head >= r.anchor && p < r.anchor { anchor = next_grapheme(text,r.anchor,aligned); }
    else if r.head < r.anchor && p >= r.anchor { anchor = prev_grapheme(text,r.anchor,aligned); }
    if anchor <= p { return range(anchor,next_grapheme(text,p,aligned)); }
    return range(anchor, p);
}

// Compact a sorted array in place. The original primary may be merged into
// a larger range, so track membership throughout the entire merge chain.
fn compact_ranges(ranges: Range[>..]&, primary: i64&, original: Range, adjacent: bool) {
    var write = 0;
    for i in ranges.len {
        let r = ranges[i];
        if write > 0 && (overlaps(ranges[write - 1], r) || (adjacent && hi(ranges[write - 1]) == lo(r))) {
            ranges[write - 1] = merge(ranges[write - 1], r);
        } else {
            ranges[write] = r;
            write += 1;
        }
        if r.anchor == original.anchor && r.head == original.head { primary = write - 1; }
    }
    ranges.pop_n(ranges.len - write);
}

fn normalize(ranges: Range[>..]&, primary: i64&) {
    if ranges.len <= 1 { primary = 0; return; }
    let idx = primary;
    let original = ranges[clamp(idx, 0, ranges.len - 1)];
    for i in 1..ranges.len {
        if lo(ranges[i]) < lo(ranges[i - 1]) {
            sort(ranges) { a, b => lo(a) < lo(b) };
            break;
        }
    }
    compact_ranges(ranges, primary, original, false);
}

fn ensure_invariants(text: const u8[:], ranges: Range[>..]&, primary: i64&) {
    if ranges.len == 0 { ranges.push(point(0)); }
    var state = GraphemeBoundaryCursor {};
    for &r in ranges {
        r.anchor = clamp(r.anchor, 0, text.len);
        r.head = clamp(r.head, 0, text.len);
        if ranges.len == 1 { r = grapheme_aligned(text, min_width_1(text, r)); continue; }
        let first = lo(r);
        let last = hi(r);
        let a,_ = boundary_bounds(text,state,first);
        var b = last;
        if first == last { b = boundary_next(text,state,last); }
        else {
            let _,end = boundary_bounds(text,state,last);
            b = end;
        }
        let aligned = with_direction(range(a,b),r.anchor <= r.head);
        if r.anchor != aligned.anchor { r.old_col = -1; r.old_row = 0; }
        r.anchor = aligned.anchor;
        r.head = aligned.head;
    }
    normalize(ranges, primary);
}

fn merge_ranges(ranges: Range[>..]&, primary: i64&) {
    if ranges.len > 0 {
        ranges[0] = merge(ranges[0], ranges[ranges.len - 1]);
        ranges.pop_n(ranges.len - 1);
    }
    primary = 0;
}

fn merge_consecutive_ranges(ranges: Range[>..]&, primary: i64&) {
    if ranges.len <= 1 { primary = 0; return; }
    compact_ranges(ranges, primary, ranges[primary], true);
}

// Split all selected lines before their terminators. Empty lines have a
// point at the terminator. A trailing newline does not add a final point.
fn split_on_newline(text: const u8[:], ranges: Range[>..]&, primary: i64&) {
    let _ = split_lines_bounded(text,ranges,primary,text.len+1);
}

fn split_lines_bounded(text: const u8[:], ranges: Range[>..]&, primary: i64&, limit: i64) -> bool {
    var result: Range[>..] = [];
    for r in ranges {
        if result.len >= limit { return false; }
        if r.anchor == r.head { result.push(r); continue; }
        var start = lo(r);
        let end = hi(r);
        for i in start..end {
            if text[i] != '\n' { continue; }
            let stop = if i > start && text[i - 1] == '\r' { i - 1 } else { i };
            if result.len >= limit { return false; }
            result.push(range(start, stop));
            start = i + 1;
        }
        if start < end {
            if result.len >= limit { return false; }
            result.push(range(start, end));
        }
    }
    ranges.clear();
    ranges.append(result);
    primary = 0;
    normalize(ranges, primary);
    return true;
}

// Unique starts of the lines touched by normalized ranges. Scan forward
// through each selected block only once, including a final empty cursor.
struct SelectedLines { index: i64 = 0, previous: i64 = -1, limit: i64 = 0 }

fn selected_line(text: const u8[:], ranges: const Range[:], it: SelectedLines&) -> i64 {
    while it.index < ranges.len {
        let r = ranges[it.index];
        if hi(r) < it.limit || (hi(r) == it.limit && lo(r) < it.limit) {
            it.index += 1;
            continue;
        }
        let p = if lo(r) < it.limit { it.limit } else { line_start(text,lo(r)) };
        if p == it.previous { it.index += 1; continue; }
        it.previous = p;
        it.limit = next_line(text,p);
        if it.limit <= p || it.limit >= hi(r) { it.index += 1; }
        return p;
    }
    return -1;
}

fn selected_line_starts(text: const u8[:], ranges: const Range[:], starts: i64[>..]&) {
    var it = SelectedLines {};
    while true {
        let start = selected_line(text,ranges,it);
        if start < 0 { break; }
        starts.push(start);
    }
}
