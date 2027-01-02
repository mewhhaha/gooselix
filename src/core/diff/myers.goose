// Linear-space Myers searches for character changes and very repetitive
// files. Adapted from imara-diff 0.2.0's myers.rs, myers/preprocess.rs and
// myers/middle_snake.rs by Pascal Kuthe (Apache-2.0, see LICENSE-APACHE).
// Goose keeps both frontiers in bounded slices and uses an explicit stack.
namespace diff;

import std;
import dictionary;

// The editor uses imara-diff 0.2.0. Git's three algorithms use the fork
// in gix-imara-diff 0.2.3 (Apache-2.0), including its updated pruning
// window and the forward intersection for odd edit distances.
enum Algorithm { Editor, Myers, Minimal, Histogram }

// imara-diff rounds the bit length down to an even number before halving it.
fn root_limit(n: i64) -> i64 {
    var v = n;
    var limit = 1;
    while v >= 2 { limit *= 2; v /= 4; }
    limit
}

root struct Tokens {
    ids: i64[>..] = [],
    original: i64[>..] = [],
}

fn prune(current: const i64[:], other: const i64[:], changed: bool[:], out: Tokens&, tokens: i64, git: bool) {
    // Character values are sparse, while the histogram pass already
    // assigned compact IDs to lines. Avoid a second hash table for them.
    var counts = dictionary<i64, i64> {};
    var dense: i64[>..] = [];
    if tokens > 0 {
        dense.resize(tokens, 0);
        for id in other { dense[id]++; }
    } else {
        for token in other {
            let n .= counts.get_or_insert(token, 0);
            n++;
        }
    }
    let limit = min(1024, root_limit(current.len));
    var frequency: u8[>..] = [];
    for token in current {
        var count = 0;
        if tokens > 0 { count = dense[token]; }
        else {
            let n .= counts.get(token);
            if n { count = n; }
        }
        if count == 0 { frequency.push(0); }
        else if count >= limit { frequency.push(2); }
        else { frequency.push(1); }
    }

    // Always drop lines absent from the opposite side. Very common lines
    // are also dropped between sufficiently long runs of unmatched tokens.
    // The left scan in 0.2.0 starts at offset 100 for positions past 100.
    // Accumulating its counts avoids a quadratic walk on repeated lines.
    var missing = 0;
    var common = 0;
    for status, i in frequency {
        if git && missing+common > 100 {
            if frequency[i-101] == 0 { missing--; }
            else { common--; }
        } else if !git && i == 101 {
            missing = if frequency[100] == 0 { 1 } else { 0 };
            common = if frequency[100] == 2 { 1 } else { 0 };
        }
        if status == 0 { missing++; changed[i] = true; continue; }
        if status == 1 { missing = 0; common = 0; }
        else {
            var remove = false;
            if missing > 0 {
                var subsequent = 0;
                var total = common;
                for j in i..min(i + 100, current.len) {
                    if frequency[j] == 1 { break; }
                    if frequency[j] == 0 { subsequent++; }
                    else { total++; }
                }
                remove = subsequent > 0 && missing + subsequent > 3 * total;
            }
            common++;
            if remove { changed[i] = true; continue; }
        }
        out.ids.push(current[i]);
        out.original.push(i);
    }
}

struct Wave { lo: i64, hi: i64 }

// Extend reachable diagonals by one edit in each direction, retaining the
// longest run of identical tokens on each. Reuse the previous d-1 entries
// on diagonals of opposite parity to detect intersections.
fn extend_wave(a: const i64[:], b: const i64[:], bounds: Wave&, x_at: i64[:],
               opposite: Wave, other: const i64[:], back: bool, intersect: bool) -> i64, i64, bool {
    let center = b.len + 1;
    let unreachable = if back { 2147483647 } else { -2147483648 };
    if bounds.lo > -b.len {
        bounds.lo--;
        x_at[center + bounds.lo - 1] = unreachable;
    } else { bounds.lo++; }
    if bounds.hi < a.len {
        bounds.hi++;
        x_at[center + bounds.hi + 1] = unreachable;
    } else { bounds.hi--; }
    var snake = false;
    var k = bounds.hi;
    while k >= bounds.lo {
        let left = x_at[center + k - 1];
        let right = x_at[center + k + 1];
        var x = if back { min(left, right - 1) } else { max(left + 1, right) };
        let start = x;
        var y = x - k;
        if back {
            while x > 0 && y > 0 && a[x - 1] == b[y - 1] { x--; y--; }
        } else {
            while x < a.len && y < b.len && a[x] == b[y] { x++; y++; }
        }
        if start - x > 20 || x - start > 20 { snake = true; }
        x_at[center + k] = x;
        if intersect && k >= opposite.lo && k <= opposite.hi {
            let at = other[center+k];
            if (back && x <= at) || (!back && x >= at) { return x, y, snake; }
        }
        k -= 2;
    }
    return -1, -1, snake;
}

// A long common run can end an expensive search early. Confirm the last
// twenty matched tokens before accepting the split.
fn long_run(a: const i64[:], b: const i64[:], bounds: Wave,
            wave: const i64[:], back: bool, cost: i64) -> i64, i64 {
    var best = 4 * cost;
    var p = -1;
    var q = -1;
    var k = bounds.hi;
    while k >= bounds.lo {
        let x = wave[b.len + 1 + k];
        let y = x - k;
        let i = if back { x } else { x - 20 };
        let j = if back { y } else { y - 20 };
        if i >= 0 && j >= 0 && i + 20 < a.len && j + 20 < b.len {
            let distance = if back { a.len + b.len - x - y } else { x + y };
            let score = distance + max(k, -k);
            if score > best && a[i..i + 20] == b[j..j + 20] {
                best = score;
                p = x;
                q = y;
            }
        }
        k -= 2;
    }
    return p, q;
}

fn furthest(n: i64, m: i64, bounds: Wave, wave: const i64[:], back: bool) -> i64, i64 {
    var distance = -1;
    var p = 0;
    var q = 0;
    var k = bounds.hi;
    while k >= bounds.lo {
        let x = max(max(0, k), min(min(n, m + k), wave[m + 1 + k]));
        let y = x - k;
        let d = if back { n + m - x - y } else { x + y };
        if d > distance { distance = d; p = x; q = y; }
        k -= 2;
    }
    return p, q;
}

fn bisect(a: const i64[:], b: const i64[:], front: i64[:], back: i64[:],
          limit: i64, minimal: bool, git: bool) -> i64, i64, bool, bool {
    let delta = a.len - b.len;
    var f = Wave { 0, 0 };
    var r = Wave { delta, delta };
    front[b.len + 1] = 0;
    back[a.len + 1] = a.len;
    let odd = git && (delta&1) != 0;
    for d in limit + 1 {
        let fx, fy, left = extend_wave(a, b, f, front, r, back, false, odd);
        if fx >= 0 && fy >= 0 { return fx, fy, true, true; }
        let x, y, right = extend_wave(a, b, r, back, f, front, true, !odd);
        if x >= 0 && y >= 0 { return x, y, true, true; }
        if !minimal && d > 256 && (left || right) {
            let px, py = long_run(a, b, f, front, false, d);
            if px >= 0 { return px, py, true, false; }
            let qx, qy = long_run(a, b, r, back, true, d);
            if qx >= 0 { return qx, qy, false, true; }
        }
    }
    let x, y = furthest(a.len, b.len, f, front, false);
    let u, v = furthest(a.len, b.len, r, back, true);
    if x + y > a.len + b.len - u - v { return x, y, true, false; }
    return u, v, false, true;
}

struct Box { x: i64, end_x: i64, y: i64, end_y: i64, minimal: bool }

fn myers(before: const i64[:], after: const i64[:], removed: bool[:], added: bool[:],
         tokens: i64 = 0, algorithm: Algorithm = Algorithm.Editor) {
    var a = Tokens {};
    var b = Tokens {};
    let git = algorithm != Algorithm.Editor;
    prune(before, after, removed, a, tokens, git);
    prune(after, before, added, b, tokens, git);
    let n = a.ids.len + b.ids.len + 3;
    let limit = max(256, root_limit(n));
    var front: i64[>..] = [];
    var back: i64[>..] = [];
    front.resize(n, 0);
    back.resize(n, 0);
    var stack: Box[>..<] = [];
    stack.push(Box { 0, a.ids.len, 0, b.ids.len, algorithm == Algorithm.Minimal });
    while stack.len > 0 {
        var h = stack.pop();
        while h.x < h.end_x && h.y < h.end_y && a.ids[h.x] == b.ids[h.y] { h.x++; h.y++; }
        while h.x < h.end_x && h.y < h.end_y && a.ids[h.end_x - 1] == b.ids[h.end_y - 1] {
            h.end_x--;
            h.end_y--;
        }
        if h.x < h.end_x && h.y < h.end_y {
            let i, j, low, high = bisect(a.ids[h.x..h.end_x], b.ids[h.y..h.end_y],
                                         front, back, limit, h.minimal, git);
            let p = h.x + i;
            let q = h.y + j;
            if p >= h.x && p <= h.end_x && q >= h.y && q <= h.end_y &&
               (p > h.x || q > h.y) && (p < h.end_x || q < h.end_y) {
                stack.push(Box { p, h.end_x, q, h.end_y, high });
                stack.push(Box { h.x, p, h.y, q, low });
                continue;
            }
        }
        for i in h.x..h.end_x { removed[a.original[i]] = true; }
        for i in h.y..h.end_y { added[b.original[i]] = true; }
    }
}
