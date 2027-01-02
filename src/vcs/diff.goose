// helix-vcs/src/diff.rs. All hunk ranges are zero-based, half-open lines.
namespace vcs;

import std;
import stdx.bytes;
import vcs.diff.line_cache;

struct Hunk {
    before_start: i64 = -1, before_end: i64 = -1,
    after_start: i64 = -1, after_end: i64 = -1,
}

fn invert(h: Hunk) -> Hunk { Hunk { h.after_start, h.after_end, h.before_start, h.before_end } }

fn kind(h: Hunk) -> const u8[:] {
    if h.before_start == h.before_end { return "add"; }
    if h.after_start == h.after_end { return "delete"; }
    "change"
}

fn perform_diff(base: const u8[:], cache: const i64[:], doc: const u8[:], hunks: Hunk[>..]&) -> bool {
    hunks.clear();
    if base.len > MAX_DIFF_BYTES || cache.len < 2 || cache[cache.len - 1] != base.len { return false; }
    if bytes::same(base, doc) { return true; }
    var after: i64[>..] = [];
    if !index_document(doc, after) { return false; }
    var changes: diff::Change[>..] = [];
    if !diff::line_changes(base, doc, cache, after, changes) { return false; }
    for c in changes {
        hunks.push(Hunk { c.start, c.end, c.a, c.b });
    }
    true
}

fn diff_hunks(base: const u8[:], doc: const u8[:], hunks: Hunk[>..]&) -> bool {
    hunks.clear();
    var cache: i64[>..] = [];
    return index_base(base, cache) && perform_diff(base, cache, doc, hunks);
}

fn nth_hunk(hunks: const Hunk[:], index: i64, inverted: bool = false) -> Hunk {
    if index < 0 || index >= hunks.len { return Hunk {}; }
    if inverted { return invert(hunks[index]); }
    hunks[index]
}

fn next_hunk(hunks: const Hunk[:], line: i64, inverted: bool = false) -> i64 {
    var p = 0;
    var q = hunks.len;
    while p < q {
        let mid = (p + q) / 2;
        if nth_hunk(hunks, mid, inverted).after_start <= line { p = mid + 1; }
        else { q = mid; }
    }
    if p == hunks.len { return -1; }
    p
}

fn prev_hunk(hunks: const Hunk[:], line: i64, inverted: bool = false) -> i64 {
    var p = 0;
    var q = hunks.len;
    while p < q {
        let mid = (p + q) / 2;
        let h = nth_hunk(hunks, mid, inverted);
        // An empty removal still occupies one row in the gutter.
        if h.after_end <= line && h.after_start < line { p = mid + 1; }
        else { q = mid; }
    }
    p - 1
}

fn hunk_at(hunks: const Hunk[:], line: i64, include_removal: bool = true, inverted: bool = false) -> i64 {
    let next = next_hunk(hunks, line, inverted);
    let at = (if next < 0 { hunks.len } else { next }) - 1;
    if at < 0 { return -1; }
    let h = nth_hunk(hunks, at, inverted);
    // An exact binary-search hit in Diff::hunk_at also returns a pure
    // deletion. The removal flag only applies to the predecessor case.
    if h.after_start == line || h.after_end > line { return at; }
    -1
}

struct LineRange { start: i64, end: i64 }

fn hunks_intersecting_line_ranges(hunks: const Hunk[:], ranges: const LineRange[:],
                                  hits: i64[>..]&, inverted: bool = false) {
    hits.clear();
    var i = 0;
    for r in ranges {
        if i >= hunks.len { break; }
        if nth_hunk(hunks, i, inverted).after_end < r.start {
            var end = hunks.len;
            while i < end {
                let middle = (i + end) / 2;
                if nth_hunk(hunks, middle, inverted).after_end < r.start { i = middle + 1; }
                else { end = middle; }
            }
        }
        while i < hunks.len {
            let h = nth_hunk(hunks, i, inverted);
            if h.after_start > r.end { break; }
            if h.after_end >= r.start { hits.push(i); }
            i++;
        }
    }
}
