// Process records must remain indexable as the registry grows. A separate
// root struct per process would require a fixed number of Wasm stacks. Use
// stable pools instead. Every nonempty span belongs to exactly one field.
// Reallocation can move that field, so callers must read it again after a
// mutation and must never retain borrowed slices across protocol dispatch.
namespace svc_pool;

import slice_pool;
import slice_pool_internal;
import os;
import stdx.pool;

var byte_pool = slice_pool<u8> {};
var integer_pool = slice_pool<i64> {};

struct Span { at: i64 = 0, len: i64 = 0, capacity: i64 = 0 }

fn view<T>(pool: slice_pool<T>&, target: Span) -> T[:] {
    pool.items[target.at..target.at + target.len]
}

// Callers initialize every new element. Keep short allocations on growth
// and release the entire capacity on session teardown.
fn grow<T>(pool: slice_pool<T>&, target: Span&, end: i64) {
    let next = if target.capacity == 0 { alloc_slice(pool, end) }
               else { realloc_slice(pool, pool.items[target.at..target.at + target.capacity], end) };
    target.at = pool.items.range_index(next);
    target.capacity = end;
}

// The last run of a pool grows in place. Others move, so they need room.
fn last_run<T>(pool: const slice_pool<T>&, target: Span) -> bool {
    target.capacity > 0 && target.at + target.capacity == pool.items.len
}

fn capacity<T>(pool: const slice_pool<T>&, target: Span, n: i64) -> i64 {
    if last_run(pool, target) { return n; }
    max(n, target.capacity + max(1, target.capacity / 2))
}

fn resize<T>(pool: slice_pool<T>&, target: Span&, n: i64) {
    if n > target.capacity { grow(pool, target, capacity(pool, target, n)); }
    target.len = n;
}

// Leave the original span untouched on failure. Try the exact count
// when 50% growth would no longer fit in the shared arena.
fn reserve<T>(pool: slice_pool<T>&, target: Span&, n: i64, limit: i64) -> bool {
    if n < 0 || n > limit { return false; }
    if n <= target.capacity { return true; }
    var end = capacity(pool, target, n);
    if !pooled::fits(pool, end, limit, target.at, target.capacity) {
        if n == end || !pooled::fits(pool, n, limit, target.at, target.capacity) { return false; }
        end = n;
    }
    grow(pool, target, end);
    true
}

fn release<T>(pool: slice_pool<T>&, target: Span&) {
    if target.capacity > 0 { free_slice(pool, pool.items[target.at..target.at + target.capacity]); }
    target = Span {};
}

fn replace<T>(pool: slice_pool<T>&, target: Span&, value: const T[:]) {
    if target.capacity == 0 && value.len > 0 {
        let result = alloc_copy(pool, value);
        target = Span { pool.items.range_index(result), value.len, value.len };
    } else {
        resize(pool, target, value.len);
        if value.len > 0 { view(pool, target).move_from(value); }
    }
}

enum Copy { Pending, Ready, NoSpace }

// Start with an empty span and an external source that stays unchanged
// until the copy completes. Reserve the existing part of the free run up
// front, then append new elements in bounded chunks, without zero-filling.
// If another writer claims the tail before the next turn, leave its data
// untouched and return the partial run to the caller for release.
fn copy_until<T>(pool: slice_pool<T>&, target: Span&, source: const T[:],
                 quantum: i64, limit: i64, deadline_ns: i64) -> Copy {
    copy_part(pool, target, source, 0, source.len, quantum, limit, deadline_ns)
}

// Parts of one allocation may live in disjoint source slices. Revisit
// the same parts in order on each turn, skipping bytes already copied.
fn copy_part<T>(pool: slice_pool<T>&, target: Span&, source: const T[:],
                first: i64, total: i64, quantum: i64, limit: i64, deadline_ns: i64) -> Copy {
    if quantum <= 0 || first < 0 || target.len < first || target.len > total ||
       source.len > total - first { return Copy.NoSpace; }
    let last = first + source.len;
    if target.len >= last { return Copy.Ready; }
    if target.capacity == 0 {
        if !pooled::fits(pool, total, limit) { return Copy.NoSpace; }
        target.at = slice_pool_detail::place(pool.nodes, pool.tree, pool.items.len, total);
        target.capacity = min(total, pool.items.len - target.at);
    }
    while target.len < last {
        let end = min(target.len + quantum, last);
        let covered = min(end, target.capacity);
        if covered < end {
            if target.at + covered != pool.items.len { return Copy.NoSpace; }
            pool.items.append(source[covered - first..end - first]);
            target.capacity = end;
        }
        if covered > target.len {
            pool.items[target.at + target.len..target.at + covered].copy_from(source[target.len - first..covered - first]);
        }
        target.len = end;
        if deadline_ns >= 0 && clock_ns() >= deadline_ns { return Copy.Pending; }
    }
    Copy.Ready
}

fn append<T>(pool: slice_pool<T>&, target: Span&, value: const T[:]) {
    if value.len == 0 { return; }
    if target.len == 0 { replace(pool, target, value); return; }
    let old = target.len;
    if last_run(pool, target) {
        // New elements need no defaults first.
        let inside = min(value.len, target.capacity - old);
        pool.items[target.at + old..target.at + old + inside].move_from(value[..inside]);
        pool.items.append(value[inside..]);
        target.len += value.len;
        target.capacity = max(target.capacity, target.len);
        return;
    }
    resize(pool, target, old + value.len);
    view(pool, target)[old..].move_from(value);
}

fn append_within<T>(pool: slice_pool<T>&, target: Span&, value: const T[:], limit: i64) -> bool {
    let n = target.len + value.len;
    let fits = if last_run(pool, target) { pooled::fits(pool, n, limit, target.at, target.capacity) }
               else { reserve(pool, target, n, limit) };
    if fits { append(pool, target, value); }
    fits
}

fn push<T>(pool: slice_pool<T>&, target: Span&, value: T) {
    let old = target.len;
    resize(pool, target, old + 1);
    pool.items[target.at + old] = value;
}

fn bytes(target: Span) -> u8[:] { view(byte_pool, target) }
fn ints(target: Span) -> i64[:] { view(integer_pool, target) }
fn clear(target: Span&) { release(byte_pool, target); }
fn set(target: Span&, value: const u8[:]) { replace(byte_pool, target, value); }
fn add(target: Span&, value: const u8[:]) { append(byte_pool, target, value); }
fn byte(target: Span&, value: u8) { push(byte_pool, target, value); }
