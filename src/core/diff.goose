// helix-core/src/diff.rs. Ranges refer to gaps in the original texts. Compare
// complete lines first, then refine only the changed parts at UTF-8 boundaries.
namespace diff;

import std;
import platform.linux;
import binary;
import core.chars;
import core.line_ending;
import core.diff.postprocess;
import core.diff.myers;
import stdx.bytes;

let MAX_CHAR_DIFF_CHARS = 16 * 1024;

struct Change {
    start: i64 = 0, end: i64 = 0,
    a: i64 = 0, b: i64 = 0,
}

root struct Input {
    before: i64[>..] = [], after: i64[>..] = [],
    before_offsets: i64[>..] = [], after_offsets: i64[>..] = [],
    tokens: i64 = 0,
}

fn index_lines(text: const u8[:], offsets: i64[>..]&, limit: i64) -> bool {
    offsets.clear();
    let bound = min(limit, unix::document_limit() / 8 - 1);
    if bound <= 0 { return false; }
    offsets.push(0);
    var at = hx::next_lf(text, 0);
    while at < text.len {
        if offsets.len >= bound { return false; }
        offsets.push(at + 1);
        at = hx::next_lf(text, at + 1);
    }
    // Like Rope::lines, include the empty line after a trailing newline.
    offsets.push(text.len);
    true
}

// Intern the shorter side into a table of 1-based line numbers. The
// underlying bytes already live in the document, so storing another
// slice and hash in each slot would waste space on large changes.
// Lines absent from the shorter side cannot match any token across
// the two inputs and can safely share a single unmatched ID.
fn intern_lines(text: const u8[:], offsets: const i64[:], ids: i64[>..]&,
                other: const u8[:], starts: const i64[:], mapped: i64[>..]&) -> i64 {
    var table: u32[>..] = [];
    let n = offsets.len - 1;
    table.resize(n + n / 2 + 1, 0);
    var tokens = 0;
    for side in 2 {
        let data = if side == 0 { text } else { other };
        let index = if side == 0 { offsets } else { starts };
        for i in index.len - 1 {
            let line = data[index[i]..index[i + 1]];
            var at = (line.hash() % (table.len as u64)) as i64;
            var id = tokens;
            loop {
                let found = table[at] as i64 - 1;
                if found < 0 {
                    if side == 0 { table[at] = (i + 1) as u32; tokens++; }
                    break;
                }
                if bytes::same(line, text[offsets[found]..offsets[found + 1]]) {
                    id = ids[found];
                    break;
                }
                at++;
                if at == table.len { at = 0; }
            }
            if side == 0 { ids.push(id); }
            else { mapped.push(id); }
        }
    }
    tokens + 1
}

fn continuation(b: u8) -> bool { (b & 192) == 128 }

fn characters(text: const u8[:], ids: i64[>..]&, offsets: i64[>..]&, limit: i64) -> bool {
    ids.clear();
    offsets.clear();
    for b, i in text {
        if continuation(b) && ids.len > 0 {
            ids[ids.len - 1] = ((ids[ids.len - 1] << 8) | b) & 4294967295;
        } else {
            if ids.len >= limit { return false; }
            offsets.push(i);
            ids.push(b);
        }
    }
    offsets.push(text.len);
    true
}

fn equal_edges(before: const u8[:], after: const u8[:]) -> i64, i64 {
    let n = min(before.len, after.len);
    var prefix = bytes::equal_prefix(before, after);
    while prefix > 0 && ((prefix < before.len && continuation(before[prefix])) ||
                         (prefix < after.len && continuation(after[prefix]))) { prefix--; }
    var suffix = 0;
    while suffix + 8 <= n - prefix && binary::u64le(before, before.len-suffix-8) ==
                                      binary::u64le(after, after.len-suffix-8) { suffix += 8; }
    while suffix < n - prefix && before[before.len - suffix - 1] == after[after.len - suffix - 1] {
        suffix++;
    }
    while suffix > 0 && (continuation(before[before.len - suffix]) ||
                         continuation(after[after.len - suffix])) { suffix--; }
    return prefix, suffix;
}

fn emit(out: Change[>..]&, h: Change) {
    if h.start == h.end && h.a == h.b { return; }
    if out.len > 0 {
        let last .= out[out.len - 1];
        if last.end == h.start && last.b == h.a {
            last.end = h.end;
            last.b = h.b;
            return;
        }
    }
    out.push(h);
}

root struct Work {
    // Reuse the histogram across subproblems.
    first: i64[>..] = [], count: i64[>..] = [], next: i64[>..] = [],
    stack: Change[>..<] = [],
}

// Anchor selection follows imara-diff 0.2.0's histogram/lcs.rs, Pascal
// Kuthe, Apache-2.0 (diff/LICENSE-APACHE). The Goose implementation uses
// reverse-linked indices and an explicit stack instead of pooled lists.
fn histogram(a: const i64[:], b: const i64[:], work: Work&) -> Change, bool {
    // Prefer long common runs containing rare lines. Highly repetitive
    // regions fall back to Myers. Return whether there is *any* shared token.
    for id in a { work.first[id] = -1; work.count[id] = 0; }
    for id in b { work.first[id] = -1; work.count[id] = 0; }
    for id in a { work.count[id]++; }
    for i in a.len {
        let p = a.len - i - 1;
        let id = a[p];
        if work.count[id] > 64 { work.count[id]--; continue; }
        work.next[p] = work.first[id];
        work.first[id] = p;
    }
    var best = Change {};
    var rare = 64;
    var common = false;
    var j = 0;
    while j < b.len {
        let id = b[j];
        var i = work.first[id];
        if i >= 0 { common = true; }
        if i < 0 || work.count[id] > rare { j++; continue; }
        var skip = j + 1;
        while i >= 0 {
            var low = i;
            var high = i + 1;
            var frequency = work.count[id];
            while low > 0 && j + low > i && a[low - 1] == b[j + low - i - 1] {
                low--;
                frequency = min(frequency, work.count[a[low]]);
            }
            while high < a.len && j + high - i < b.len && a[high] == b[j + high - i] {
                frequency = min(frequency, work.count[a[high]]);
                high++;
            }
            if high - low > best.end - best.start || frequency < rare {
                best = Change { low, high, j + low - i, j + high - i };
                rare = frequency;
            }
            // Skip occurrences through the end of the matched run in
            // the second input, matching imara-diff's tie breaking.
            let stop = j + high - i;
            skip = max(skip, stop);
            i = work.next[i];
            while i >= 0 && i <= stop { i = work.next[i]; }
        }
        j = skip;
    }
    if rare == 64 { return Change {}, common; }
    return best, common;
}

// When every shared line occurs once on each side and the order is
// unchanged, every choice of Histogram anchor yields the same matching.
// Join these anchors in one pass so a long series of equally short changes
// does not repeatedly rescan the entire remaining suffix.
fn ordered_anchors(before: const i64[:], after: const i64[:], positions: i64[:],
                   removed: bool[:], added: bool[:]) -> bool {
    for id, i in before {
        positions[id] = if positions[id] == -1 { i } else { -2 };
    }
    var previous = -1;
    for id in after {
        let at = positions[id];
        if at == -1 { continue; }
        if at <= previous { return false; }
        previous = at;
    }
    for &value in removed { value = true; }
    for id, i in after {
        let at = positions[id];
        if at < 0 { added[i] = true; }
        else { removed[at] = false; }
    }
    true
}

fn histogram_masks(input: const Input&, removed: bool[:], added: bool[:], algorithm: Algorithm) -> bool {
    var work = Work {};
    var full = Change { 0, input.before.len, 0, input.after.len };
    while full.start < full.end && full.a < full.b && input.before[full.start] == input.after[full.a] {
        full.start++;
        full.a++;
    }
    while full.start < full.end && full.a < full.b && input.before[full.end - 1] == input.after[full.b - 1] {
        full.end--;
        full.b--;
    }
    work.first.resize(input.tokens, -1);
    if ordered_anchors(input.before[full.start..full.end], input.after[full.a..full.b], work.first,
                       removed[full.start..full.end], added[full.a..full.b]) { return true; }
    work.count.resize(input.tokens, 0);
    work.next.resize(input.before.len, 0);
    let limit = unix::document_limit();
    work.stack.push(full);
    while work.stack.len > 0 {
        let h = work.stack.pop();
        if h.start < h.end && h.a < h.b {
            let a = input.before[h.start..h.end];
            let b = input.after[h.a..h.b];
            let split, common = histogram(a, b, work);
            if split.end > 0 {
                if work.stack.len + 2 > limit / 32 { return false; }
                work.stack.push(Change { h.start + split.end, h.end, h.a + split.b, h.b });
                work.stack.push(Change { h.start, h.start + split.start, h.a, h.a + split.a });
                continue;
            }
            if common {
                if a.len + b.len + 3 > limit / 8 { return false; }
                myers(a, b, removed[h.start..h.end], added[h.a..h.b], input.tokens, algorithm);
                continue;
            }
        }
        for i in h.start..h.end { removed[i] = true; }
        for i in h.a..h.b { added[i] = true; }
    }
    true
}

fn collect_changes(removed: const bool[:], added: const bool[:], out: Change[>..]&) -> bool {
    let limit = unix::document_limit() / 32;
    var i = 0;
    var j = 0;
    while i < removed.len || j < added.len {
        let p = run_end(removed, i);
        let q = run_end(added, j);
        if p > i || q > j {
            if out.len >= limit { out.clear(); return false; }
            out.push(Change { i, p, j, q });
        }
        i = p + 1;
        j = q + 1;
    }
    true
}

fn character_changes(input: const Input&, out: Change[>..]&) {
    out.clear();
    var removed: bool[>..] = [];
    var added: bool[>..] = [];
    removed.resize(input.before.len, false);
    added.resize(input.after.len, false);
    myers(input.before, input.after, removed, added);
    let _ = collect_changes(removed, added, out);
}

// A one-line edit in a large document should not intern millions of
// unchanged lines twice. Trim only complete common lines, exactly as the
// histogram pass does, keeping full masks so the indentation heuristic
// can still slide hunks across the boundaries of that common region.
fn line_masks(before: const u8[:], after: const u8[:], old: const i64[:], new: const i64[:],
              removed: bool[>..]&, added: bool[>..]&, algorithm: Algorithm) -> bool {
    var a = old.len - 1;
    var b = new.len - 1;
    var start = 0;
    while start < min(a, b) && bytes::same(before[old[start]..old[start + 1]], after[new[start]..new[start + 1]]) {
        start++;
    }
    while a > start && b > start && bytes::same(before[old[a - 1]..old[a]], after[new[b - 1]..new[b]]) {
        a--;
        b--;
    }
    removed.clear();
    added.clear();
    removed.resize(old.len - 1, false);
    added.resize(new.len - 1, false);
    if a == start || b == start {
        for i in start..a { removed[i] = true; }
        for i in start..b { added[i] = true; }
    } else {
        var input = Input {};
        let left = old[start..a + 1];
        let right = new[start..b + 1];
        input.tokens = if a <= b { intern_lines(before, left, input.before, after, right, input.after) }
                       else { intern_lines(after, right, input.after, before, left, input.before) };
        if algorithm == Algorithm.Editor || algorithm == Algorithm.Histogram {
            if !histogram_masks(input, removed[start..a], added[start..b], algorithm) { return false; }
        } else {
            if a+b-2*start+3 > unix::document_limit()/8 { return false; }
            myers(input.before, input.after, removed[start..a], added[start..b], input.tokens, algorithm);
        }
    }
    true
}

fn line_changes(before: const u8[:], after: const u8[:], old: const i64[:], new: const i64[:],
                out: Change[>..]&) -> bool {
    out.clear();
    if before == after { return true; }
    var removed: bool[>..] = [];
    var added: bool[>..] = [];
    if !line_masks(before, after, old, new, removed, added, Algorithm.Editor) { return false; }
    slide(after, new, added, removed);
    slide(before, old, removed, added);
    collect_changes(removed, added, out)
}

fn refine(before: const u8[:], after: const u8[:], h: Change, result: Change[>..]&) {
    let prefix, suffix = equal_edges(before[h.start..h.end], after[h.a..h.b]);
    let v = Change { h.start + prefix, h.end - suffix, h.a + prefix, h.b - suffix };
    var chars = Input {};
    if v.start == v.end || v.a == v.b ||
       !characters(before[v.start..v.end], chars.before, chars.before_offsets, MAX_CHAR_DIFF_CHARS) ||
       !characters(after[v.a..v.b], chars.after, chars.after_offsets, MAX_CHAR_DIFF_CHARS - chars.before.len) {
        emit(result, v);
        return;
    }
    var changes: Change[>..] = [];
    character_changes(chars, changes);
    for c in changes {
        emit(result, Change {
            v.start + chars.before_offsets[c.start], v.start + chars.before_offsets[c.end],
            v.a + chars.after_offsets[c.a], v.a + chars.after_offsets[c.b],
        });
    }
}

fn compare_ropes(before: const u8[:], after: const u8[:], changes: Change[>..]&) {
    changes.clear();
    if before == after { return; }
    var old: i64[>..] = [];
    var new: i64[>..] = [];
    var hunks: Change[>..] = [];
    if !index_lines(before, old, 64 * 65535) || !index_lines(after, new, 64 * 65535) ||
       !line_changes(before, after, old, new, hunks) {
        refine(before, after, Change { 0, before.len, 0, after.len }, changes);
        return;
    }
    let limit = unix::document_limit() / 32;
    for h in hunks {
        if changes.len + MAX_CHAR_DIFF_CHARS > limit {
            changes.clear();
            refine(before, after, Change { 0, before.len, 0, after.len }, changes);
            return;
        }
        refine(before, after, Change {
            old[h.start], old[h.end],
            new[h.a], new[h.b],
        }, changes);
    }
}
