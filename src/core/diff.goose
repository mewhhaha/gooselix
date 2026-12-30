// helix-core/src/diff.rs. Ranges refer to gaps in the original texts. Compare
// complete lines first, then refine only the changed parts at UTF-8 boundaries.
namespace diff;

import std;
import dictionary;
import core.diff.postprocess;
import core.diff.myers;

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
    offsets.push(0);
    for c, i in text {
        if c == '\n' {
            if offsets.len >= limit { return false; }
            offsets.push(i + 1);
        }
    }
    // Like Rope::lines, include the empty line after a trailing newline.
    offsets.push(text.len);
    true
}

fn intern_lines(table: dictionary<const u8[:],i64>&, text: const u8[:], offsets: const i64[:], ids: i64[>..]&) {
    ids.clear();
    for i in offsets.len - 1 {
        let line = text[offsets[i]..offsets[i + 1]];
        let id = table.get_or_insert(line, table.count);
        ids.push(id);
    }
}

fn lines(before: const u8[:], after: const u8[:], input: Input&, limit: i64) -> bool {
    if !index_lines(before, input.before_offsets, limit) ||
       !index_lines(after, input.after_offsets, limit) { return false; }
    var table = dictionary<const u8[:],i64> {};
    intern_lines(table, before, input.before_offsets, input.before);
    intern_lines(table, after, input.after_offsets, input.after);
    input.tokens = table.count;
    true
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
    var prefix = 0;
    while prefix < n && before[prefix] == after[prefix] { prefix++; }
    while prefix > 0 && ((prefix < before.len && continuation(before[prefix])) ||
                         (prefix < after.len && continuation(after[prefix]))) { prefix--; }
    var suffix = 0;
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

fn histogram_masks(input: const Input&, removed: bool[:], added: bool[:]) {
    var work = Work {};
    work.first.resize(input.tokens, 0);
    work.count.resize(input.tokens, 0);
    work.next.resize(input.before.len, 0);
    var full = Change { 0, input.before.len, 0, input.after.len };
    while full.start < full.end && full.a < full.b && input.before[full.start] == input.after[full.a] {
        full.start++;
        full.a++;
    }
    while full.start < full.end && full.a < full.b && input.before[full.end - 1] == input.after[full.b - 1] {
        full.end--;
        full.b--;
    }
    work.stack.push(full);
    while work.stack.len > 0 {
        let h = work.stack.pop();
        if h.start < h.end && h.a < h.b {
            let a = input.before[h.start..h.end];
            let b = input.after[h.a..h.b];
            let split, common = histogram(a, b, work);
            if split.end > 0 {
                work.stack.push(Change { h.start + split.end, h.end, h.a + split.b, h.b });
                work.stack.push(Change { h.start, h.start + split.start, h.a, h.a + split.a });
                continue;
            }
            if common {
                myers(a, b, removed[h.start..h.end], added[h.a..h.b]);
                continue;
            }
        }
        for i in h.start..h.end { removed[i] = true; }
        for i in h.a..h.b { added[i] = true; }
    }
}

fn compute(input: const Input&, before: const u8[:], after: const u8[:], out: Change[>..]&) {
    out.clear();
    var removed: bool[>..] = [];
    var added: bool[>..] = [];
    removed.resize(input.before.len, false);
    added.resize(input.after.len, false);
    if input.tokens == 0 { myers(input.before, input.after, removed, added); }
    else {
        histogram_masks(input, removed, added);
        slide(after, input.after_offsets, input.after, added, removed);
        slide(before, input.before_offsets, input.before, removed, added);
    }
    var i = 0;
    var j = 0;
    while i < removed.len || j < added.len {
        let p = run_end(removed, i);
        let q = run_end(added, j);
        if p > i || q > j { out.push(Change { i, p, j, q }); }
        i = p + 1;
        j = q + 1;
    }
}

fn line_changes(before: const u8[:], after: const u8[:], input: const Input&, out: Change[>..]&) {
    if before == after { out.clear(); return; }
    compute(input, before, after, out);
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
    compute(chars, "", "", changes);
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
    var input = Input {};
    if !lines(before, after, input, 64 * 65535) {
        refine(before, after, Change { 0, before.len, 0, after.len }, changes);
        return;
    }
    var hunks: Change[>..] = [];
    line_changes(before, after, input, hunks);
    for h in hunks {
        refine(before, after, Change {
            input.before_offsets[h.start], input.before_offsets[h.end],
            input.after_offsets[h.a], input.after_offsets[h.b],
        }, changes);
    }
}
