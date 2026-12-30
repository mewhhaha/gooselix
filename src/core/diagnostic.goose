// helix-core/src/diagnostic.rs
namespace diagnostic;

import std;
import dictionary;
import platform.linux;
import core.chars;

enum Severity { Hint, Info, Warning, Error }

fn severity(level: i64) -> Severity {
    match level {
        1 => Severity.Error,
        3 => Severity.Info,
        4 => Severity.Hint,
        _ => Severity.Warning,
    }
}

fn label(level: i64) -> const u8[:] {
    match severity(level) {
        Error => "error",
        Warning => "warning",
        Info => "info",
        Hint => "hint",
    }
}

struct Field { a: i64 = 0, b: i64 = 0 }

struct Diagnostic {
    start: i64, end: i64, line: i64, last_line: i64 = -1,
    starts_at_word: bool = false, ends_at_word: bool = false, zero_width: bool = false,
    level: i64 = 2, level_present: bool = true,
    server: i64 = 0, identifier: Field = Field {},
    unnecessary: bool = false, deprecated: bool = false,
    path: Field = Field {}, message: Field = Field {}, source: Field = Field {},
    code: Field = Field {}, data: Field = Field {},
}

root struct Diagnostics {
    entries: Diagnostic[>..] = [],
    data: u8[>..] = [],
}

fn field(d: const Diagnostics&, value: Field) -> const u8[:] { d.data[value.a..value.b] }

fn store(d: Diagnostics&, value: const u8[:]) -> Field {
    let p = d.data.len;
    d.data.append(value);
    Field { p, d.data.len }
}

fn clear(d: Diagnostics&) { d.entries.clear(); d.data.clear(); }

fn includes(sources: const u8[:], source: const u8[:]) -> bool {
    if sources.len == 0 || source.len == 0 { return false; }
    var a = 0;
    for c, i in sources {
        if c != 0 { continue; }
        if sources[a..i] == source { return true; }
        a = i + 1;
    }
    sources[a..] == source
}

// Document::replace_diagnostics sorts by (range, optional Severity,
// provider). Core Severity increases from hint to error, while protocol
// levels run in the opposite direction. Equal tuples retain wire order.
fn precedes(a: Diagnostic, b: Diagnostic, first: const u8[:], second: const u8[:]) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end < b.end; }
    if a.level_present != b.level_present { return !a.level_present; }
    if a.level_present && a.level != b.level { return a.level > b.level; }
    if a.server != b.server { return a.server < b.server; }
    let left = first[a.identifier.a..a.identifier.b];
    let right = second[b.identifier.a..b.identifier.b];
    for i in min(left.len, right.len) {
        if left[i] != right[i] { return left[i] < right[i]; }
    }
    left.len < right.len
}

// Stable merge passes operate on compact indices. Once sorted, walk the
// permutation in place. Every phase, including a long cycle, can yield at
// a deadline without keeping a reference into a document across calls.
root struct Order {
    checked: i64 = 1, width: i64 = 0, left: i64 = 0, right: i64 = 1,
    start: i64 = 0, cursor: i64 = 0, done: bool = false,
    indices: u32[>..] = [], merged: u32[>..] = [],
}

fn reset(ordering: Order&) {
    ordering.checked = 1;
    ordering.width = 0;
    ordering.left = 0;
    ordering.right = 1;
    ordering.start = 0;
    ordering.cursor = 0;
    ordering.done = false;
    ordering.indices.clear();
    ordering.merged.clear();
}

fn order_until(d: Diagnostics&, state: Order&, deadline_ns: i64) -> bool {
    if state.done { return true; }
    let n = d.entries.len;
    if state.width == 0 {
        while state.checked < n {
            let i = state.checked;
            if precedes(d.entries[i], d.entries[i - 1], d.data, d.data) { break; }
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
                !precedes(d.entries[state.indices[state.right]], d.entries[state.indices[state.left]], d.data, d.data)) {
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
                swap_at(d.entries, p, q);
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

fn order(d: Diagnostics&) {
    var state = Order {};
    let _ = order_until(d, state, -1);
}

// Push and pull diagnostics must not clear one another. Keep the provider
// (server and optional identifier) and document as separate namespaces.
enum Publication { Pending, Fresh, Combined, Overflow }
root struct Merge {
    previous: i64 = 0, incoming: i64 = 0, single: bool = true,
    headers: dictionary<u64,i64> = dictionary<u64,i64> {},
}

fn reset(state: Merge&, combined: Diagnostics&) {
    state.previous = 0;
    state.incoming = 0;
    state.single = true;
    if state.headers.count != 0 { ::clear(state.headers); }
    clear(combined);
}

// Both lists are sorted. When old entries are retained, merge them with
// new entries in one pass, keeping old entries first for ties. If nothing
// remains from the old list, the caller can directly exchange ownership.
fn combine(d: const Diagnostics&, path: const u8[:], server: i64, identifier: const u8[:],
           fresh: const Diagnostics&, unchanged: const u8[:], state: Merge&, retained: Diagnostics&,
           deadline_ns: i64) -> Publication {
    let headers .= state.headers;
    let limit = unix::document_limit();
    fn copy(src: const Diagnostics&, entry: Diagnostic, batch: i64) -> bool {
        if retained.entries.len >= limit / 192 { return false; }
        let key = (((entry.path.a as u64) << 32) | ((batch as u64) << 63)) | (entry.identifier.a as u64);
        let id = headers.get_or_insert(key, retained.entries.len);
        let shared = id < retained.entries.len;
        let size = entry.message.b - entry.message.a + entry.source.b - entry.source.a +
                   entry.code.b - entry.code.a + entry.data.b - entry.data.a;
        let extra = if shared { 0 } else { entry.path.b - entry.path.a + entry.identifier.b - entry.identifier.a };
        if retained.data.len + size + extra > limit { return false; }
        var next = entry;
        if shared {
            next.identifier = retained.entries[id].identifier;
            next.path = retained.entries[id].path;
        } else {
            next.identifier = store(retained, field(src, entry.identifier));
            next.path = store(retained, field(src, entry.path));
        }
        next.message = store(retained, field(src, entry.message));
        next.source = store(retained, field(src, entry.source));
        next.code = store(retained, field(src, entry.code));
        next.data = store(retained, field(src, entry.data));
        retained.entries.push(next);
        true
    }
    state.single = state.single && unchanged.len == 0;
    var steps = 0;
    loop {
        if deadline_ns >= 0 && steps == 256 {
            if clock_ns() >= deadline_ns { return Publication.Pending; }
            steps = 0;
        }
        steps++;
        let i = state.previous;
        let j = state.incoming;
        if i < d.entries.len {
            let entry = d.entries[i];
            if entry.server == server && field(d, entry.identifier) == identifier &&
               field(d, entry.path) == path && !includes(unchanged, field(d, entry.source)) {
                state.previous++;
                continue;
            }
            state.single = false;
        }
        if state.single { return Publication.Fresh; }
        if j < fresh.entries.len {
            let entry = fresh.entries[j];
            if includes(unchanged, field(fresh, entry.source)) { state.incoming++; continue; }
            if i >= d.entries.len || precedes(entry, d.entries[i], fresh.data, d.data) {
                if !copy(fresh, entry, 1) { return Publication.Overflow; }
                state.incoming++;
                continue;
            }
        }
        if i >= d.entries.len { return Publication.Combined; }
        if !copy(d, d.entries[i], 0) { return Publication.Overflow; }
        state.previous++;
    }
}

fn replace_provider(d: Diagnostics&, path: const u8[:], server: i64, identifier: const u8[:],
                    fresh: Diagnostics&, unchanged: const u8[:] = "") {
    var retained = Diagnostics {};
    var state = Merge {};
    order(fresh);
    let status = combine(d, path, server, identifier, fresh, unchanged, state, retained, -1);
    if status == Publication.Overflow { return; }
    clear(d);
    if status == Publication.Fresh {
        d.entries.append(fresh.entries);
        if fresh.entries.len > 0 { d.data.append(fresh.data); }
    } else {
        d.entries.append(retained.entries);
        d.data.append(retained.data);
    }
}

fn contains(entry: Diagnostic, cursor: i64) -> bool {
    cursor >= entry.start && (cursor < entry.end || (entry.zero_width && cursor == entry.start))
}

fn at(d: const Diagnostics&, path: const u8[:], cursor: i64) -> i64 {
    var best = -1;
    for entry, i in d.entries {
        if entry.start > cursor { break; }
        if !contains(entry, cursor) || field(d, entry.path) != path { continue; }
        if best < 0 || entry.level < d.entries[best].level { best = i; }
    }
    best
}

fn nearest(d: const Diagnostics&, path: const u8[:], cursor: i64, forward: bool) -> i64 {
    for k in d.entries.len {
        let i = if forward { k } else { d.entries.len - k - 1 };
        let entry = d.entries[i];
        if (if forward { entry.start > cursor } else { entry.start < cursor }) &&
           field(d, entry.path) == path { return i; }
    }
    -1
}
