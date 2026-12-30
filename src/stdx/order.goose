namespace ordering;

import std;
import os;

// Stable merge passes operate on compact indices. Once sorted, walk the
// permutation in place. Every phase, including a long cycle, can yield at
// a deadline without keeping a reference into a document across calls.
root struct Order {
    checked: i64 = 1, width: i64 = 0, left: i64 = 0, right: i64 = 1,
    start: i64 = 0, cursor: i64 = 0, done: bool = false,
    indices: u32[>..] = [], merged: u32[>..] = [],
}

fn reset(state: Order&) {
    state.checked = 1;
    state.width = 0;
    state.left = 0;
    state.right = 1;
    state.start = 0;
    state.cursor = 0;
    state.done = false;
    state.indices.clear();
    state.merged.clear();
}

fn stable_until<T, F>(items: T[:], state: Order&, deadline_ns: i64) -> bool {
    if state.done { return true; }
    let n = items.len;
    if state.width == 0 {
        while state.checked < n {
            let i = state.checked;
            if F(items[i], items[i - 1]) { break; }
            state.checked++;
            if deadline_ns >= 0 && (i & 511) == 0 && clock_ns() >= deadline_ns { return false; }
        }
        if state.checked >= n { state.done = true; return true; }
        state.width = 1;
    }
    while state.indices.len < n {
        let end = min(n, state.indices.len + 4096);
        for i in state.indices.len..end { state.indices.push(i as u32); }
        if deadline_ns >= 0 && clock_ns() >= deadline_ns { return false; }
    }
    while state.width < n {
        let mid = min(n, state.start + state.width);
        let last = min(n, mid + state.width);
        while state.merged.len < last {
            if state.left < mid && (state.right >= last ||
                !F(items[state.indices[state.right]], items[state.indices[state.left]])) {
                state.merged.push(state.indices[state.left]);
                state.left++;
            } else {
                state.merged.push(state.indices[state.right]);
                state.right++;
            }
            if deadline_ns >= 0 && (state.merged.len & 511) == 0 && clock_ns() >= deadline_ns { return false; }
        }
        state.start = last;
        if last == n {
            state.indices[..].copy_from(state.merged);
            state.merged.clear();
            state.width *= 2;
            state.start = 0;
        }
        state.left = state.start;
        state.right = state.start + state.width;
    }
    while state.start < n {
        for _ in 512 {
            let p = state.cursor;
            let q = state.indices[p] as i64;
            state.indices[p] = p as u32;
            if q != state.start {
                swap_at(items, p, q);
                state.cursor = q;
            } else {
                state.start++;
                if state.start == n { break; }
                state.cursor = state.start;
            }
        }
        if deadline_ns >= 0 && clock_ns() >= deadline_ns { return false; }
    }
    state.done = true;
    true
}
