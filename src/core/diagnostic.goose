// helix-core/src/diagnostic.rs
namespace diagnostic;

import std;
import stdx.order;
import stdx.token_list;
import dictionary;
import platform.linux;
import core.chars;
import core.transaction;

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
    unnecessary: bool = false, deprecated: bool = false, source_present: bool = false,
    path: Field = Field {}, message: Field = Field {}, source: Field = Field {},
    code: Field = Field {}, data: Field = Field {}, tags: Field = Field {},
    column: i64 = 0, // as sent, even past the end of the line
}

// The entries of one file, sorted by their starts. Typing moves all those
// behind it: from MOVED on, they are BYTES and LINES further than they say.
struct Run {
    path: Field, first: i64, past: i64,
    moved: i64, bytes: i64 = 0, lines: i64 = 0,
    // No entry reaches further than this.
    longest: i64 = 0, tallest: i64 = 0,
    // Servers can send a range that ends before it starts.
    rising: bool = true,
    counts: i64[4] = [0; 4],
}

// RUNS is empty while the entries change, and run_of() fills it.
root struct Diagnostics {
    entries: Diagnostic[>..] = [],
    data: u8[>..] = [],
    runs: Run[>..] = [],
}

fn field(d: const Diagnostics&, value: Field) -> const u8[:] { d.data[value.a..value.b] }

fn store(d: Diagnostics&, value: const u8[:]) -> Field {
    let p = d.data.len;
    d.data.append(value);
    Field { p, d.data.len }
}

// A partial entry owns the tail of an unpublished arena. Its start
// stays fixed across polls while data.len records how far we have copied.
// Revisit fields in order without retaining references to either arena.
enum Stored { Ready, Pending, Overflow }
const COPY_BYTES: i64 = 65536;

fn store_until(d: Diagnostics&, value: const u8[:], at: i64&, dest: Field&, deadline_ns: i64) -> bool {
    let first = at;
    let last = first + value.len;
    at = last;
    while d.data.len < last {
        let end = min(last, d.data.len + COPY_BYTES);
        d.data.append(value[d.data.len - first..end - first]);
        if end < last && deadline_ns >= 0 && clock_ns() >= deadline_ns { return false; }
    }
    dest = Field { first, last };
    true
}

fn clear(d: Diagnostics&) {
    d.entries.clear();
    d.data.clear();
    d.runs.clear();
}

fn find_runs(d: Diagnostics&) {
    for entry, i in d.entries {
        let last = d.runs.len-1;
        if last < 0 || (entry.path != d.runs[last].path && field(d, entry.path) != field(d, d.runs[last].path)) {
            d.runs.push(Run { path: entry.path, first: i, past: i, moved: i, .. });
        }
        let run .= d.runs[d.runs.len-1];
        if i > run.first && entry.line < d.entries[i-1].line { run.rising = false; }
        run.past = i+1;
        run.moved = run.past;
        note_size(run, entry);
        run.counts[severity_slot(entry)]++;
    }
}

fn severity_slot(entry: Diagnostic) -> i64 { if entry.level_present { clamp(entry.level, 1, 4)-1 } else { 3 } }

fn note_size(run: Run&, entry: Diagnostic) {
    run.longest = max(run.longest, entry.end-entry.start);
    run.tallest = max(run.tallest, entry.last_line-entry.line);
}

fn run_of(d: Diagnostics&, path: const u8[:]) -> Run? {
    if d.runs.len == 0 { find_runs(d); }
    for &run in d.runs { if field(d, run.path) == path { return run; } }
    null
}

fn located(d: const Diagnostics&, run: const Run&, i: i64) -> Diagnostic {
    var entry = d.entries[i];
    if i >= run.moved { shift(entry, run.bytes, run.lines); }
    entry
}

fn shift(entry: Diagnostic&, bytes: i64, lines: i64) {
    entry.start += bytes;
    entry.end += bytes;
    entry.line += lines;
    entry.last_line += lines;
}

// Let only the entries from AT on wait for their moves.
fn divide(d: Diagnostics&, run: Run&, at: i64) {
    if run.bytes != 0 || run.lines != 0 {
        for i in run.moved..at { shift(d.entries[i], run.bytes, run.lines); }
        for i in at..run.moved { shift(d.entries[i], -run.bytes, -run.lines); }
    }
    run.moved = at;
}

fn settle(d: Diagnostics&) {
    for &run in d.runs {
        divide(d, run, run.past);
        run.bytes = 0;
        run.lines = 0;
    }
}

// The first entry of RUN with REACHED(start, line), which must hold for all
// the later ones as well.
fn first_entry<REACHED>(d: const Diagnostics&, run: const Run&) -> i64 {
    var a = run.first;
    var b = run.past;
    while a < b {
        let mid = a+(b-a)/2;
        let behind = mid >= run.moved;
        let start = d.entries[mid].start+(if behind { run.bytes } else { 0 });
        let line = d.entries[mid].line+(if behind { run.lines } else { 0 });
        if REACHED(start, line) { b = mid; } else { a = mid+1; }
    }
    a
}

// Keep the ends of the entries attached to words through an edit. Only
// those that it touches need a look.
fn map_edits(d: Diagnostics&, run: Run&, old: const u8[:], t: const hx::Transaction&) {
    if t.edits.len == 0 { return; }
    let first = t.edits[0].start;
    let last = t.edits[t.edits.len-1].end;
    let from = first_entry(d, run) { start, _ => start >= first-run.longest };
    let past = first_entry(d, run) { start, _ => start > last };
    divide(d, run, past);
    var mapping = hx::Mapping {};
    var kept = from;
    for i in from..past {
        var entry = d.entries[i];
        if entry.end >= first {
            entry.start = hx::map_endpoint(old, t, mapping, entry.start,
                if entry.starts_at_word { hx::Assoc.BeforeWord } else { hx::Assoc.After });
            if entry.zero_width { entry.end = entry.start; }
            else {
                var right = mapping;
                entry.end = hx::map_endpoint(old, t, right, entry.end,
                    if entry.ends_at_word { hx::Assoc.AfterWord } else { hx::Assoc.Before });
                if entry.start >= entry.end {
                    run.counts[severity_slot(entry)]--;
                    continue;
                }
            }
            note_size(run, entry);
        }
        d.entries[kept] = entry;
        kept++;
    }
    for e in t.edits { run.bytes += e.b-e.a-(e.end-e.start); }
    let labels = d.data[..];
    var state = ordering::Order {};
    let _ = ordering::stable_until(d.entries[from..kept], state, -1) { a, b => precedes(a, b, labels, labels) };
    let dropped = past-kept;
    if dropped == 0 { return; }
    d.entries[kept..d.entries.len-dropped].move_from(d.entries[past..]);
    d.entries.pop_n(dropped);
    for &other in d.runs {
        if other.first >= past { other.first -= dropped; }
        if other.moved >= past { other.moved -= dropped; }
        if other.past >= past { other.past -= dropped; }
    }
}

fn preserved(sources: const u8[:], d: const Diagnostics&, entry: Diagnostic) -> bool {
    entry.source_present && token_list::includes(sources, field(d, entry.source))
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

// Helix first sorts a report by the position that the server sent.
fn order_until(d: Diagnostics&, state: ordering::Order&, deadline_ns: i64) -> bool {
    let labels = d.data[..];
    return ordering::stable_until(d.entries, state, deadline_ns) { a, b =>
        precedes(a, b, labels, labels) || (a.column < b.column && !precedes(b, a, labels, labels))
    };
}

// Push and pull diagnostics must not clear one another. Keep the provider
// (server and optional identifier) and document as separate namespaces.
enum Publication { Pending, Fresh, Combined, Overflow }
root struct Merge {
    previous: i64 = 0, incoming: i64 = 0, single: bool = true, partial: i64 = -1,
    headers: dictionary<u64, i64> = dictionary<u64, i64> {},
}

fn reset(state: Merge&, combined: Diagnostics&) {
    state.previous = 0;
    state.incoming = 0;
    state.single = true;
    state.partial = -1;
    if state.headers.count != 0 { ::clear(state.headers); }
    clear(combined);
}

// Both lists are sorted, the old one by file first. When old entries are retained, merge them with
// new entries in one pass, keeping old entries first for ties. If nothing
// remains from the old list, the caller can directly exchange ownership.
fn combine(d: const Diagnostics&, path: const u8[:], server: i64, identifier: const u8[:],
           fresh: const Diagnostics&, unchanged: const u8[:], state: Merge&, retained: Diagnostics&,
           deadline_ns: i64) -> Publication {
    let headers .= state.headers;
    let limit = unix::document_limit();
    fn copy(src: const Diagnostics&, entry: Diagnostic, batch: i64) -> Stored {
        if retained.entries.len >= limit / 192 { return Stored.Overflow; }
        let key = (((entry.path.a as u64) << 32) | ((batch as u64) << 63)) | (entry.identifier.a as u64);
        let id = headers.get_or_insert(key, retained.entries.len);
        let shared = id < retained.entries.len;
        let size = entry.message.b - entry.message.a + entry.source.b - entry.source.a +
                   entry.code.b - entry.code.a + entry.data.b - entry.data.a + entry.tags.b - entry.tags.a;
        let extra = if shared { 0 } else { entry.path.b - entry.path.a + entry.identifier.b - entry.identifier.a };
        if state.partial < 0 { state.partial = retained.data.len; }
        var at = state.partial;
        if at + size + extra > limit { return Stored.Overflow; }
        var next = entry;
        if shared {
            next.identifier = retained.entries[id].identifier;
            next.path = retained.entries[id].path;
        } else {
            if !store_until(retained, field(src, entry.identifier), at, next.identifier, deadline_ns) ||
               !store_until(retained, field(src, entry.path), at, next.path, deadline_ns) {
                return Stored.Pending;
            }
        }
        if !store_until(retained, field(src, entry.message), at, next.message, deadline_ns) ||
           !store_until(retained, field(src, entry.source), at, next.source, deadline_ns) ||
           !store_until(retained, field(src, entry.code), at, next.code, deadline_ns) ||
           !store_until(retained, field(src, entry.data), at, next.data, deadline_ns) ||
           !store_until(retained, field(src, entry.tags), at, next.tags, deadline_ns) {
            return Stored.Pending;
        }
        state.partial = -1;
        retained.entries.push(next);
        Stored.Ready
    }
    state.single = state.single && unchanged.len == 0;
    var steps = 0;
    var bytes = retained.data.len;
    loop {
        if deadline_ns >= 0 && (steps == 256 || retained.data.len - bytes >= COPY_BYTES) {
            if clock_ns() >= deadline_ns { return Publication.Pending; }
            steps = 0;
            bytes = retained.data.len;
        }
        steps++;
        let i = state.previous;
        let j = state.incoming;
        if i < d.entries.len {
            let entry = d.entries[i];
            if entry.server == server && field(d, entry.identifier) == identifier &&
               field(d, entry.path) == path && !preserved(unchanged, d, entry) {
                state.previous++;
                continue;
            }
            state.single = false;
        }
        if state.single { return Publication.Fresh; }
        if j < fresh.entries.len {
            let entry = fresh.entries[j];
            if preserved(unchanged, fresh, entry) { state.incoming++; continue; }
            let by_file = if i < d.entries.len { compare(path, field(d, d.entries[i].path)) } else { -1 };
            if by_file < 0 || (by_file == 0 && precedes(entry, d.entries[i], fresh.data, d.data)) {
                let copied = copy(fresh, entry, 1);
                if copied == Stored.Pending { return Publication.Pending; }
                if copied == Stored.Overflow { return Publication.Overflow; }
                state.incoming++;
                continue;
            }
        }
        if i >= d.entries.len { return Publication.Combined; }
        let copied = copy(d, d.entries[i], 0);
        if copied == Stored.Pending { return Publication.Pending; }
        if copied == Stored.Overflow { return Publication.Overflow; }
        state.previous++;
    }
}

fn replace_provider(d: Diagnostics&, path: const u8[:], server: i64, identifier: const u8[:],
                    fresh: Diagnostics&, unchanged: const u8[:] = "") {
    var retained = Diagnostics {};
    var state = Merge {};
    settle(d);
    let labels = fresh.data[..];
    var order = ordering::Order {};
    let _ = ordering::stable_until(fresh.entries, order, -1) { a, b => precedes(a, b, labels, labels) };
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

fn at(d: Diagnostics&, path: const u8[:], cursor: i64) -> i64 {
    let run .= run_of(d, path);
    guard run else { return -1; }
    var best = -1;
    let first = first_entry(d, run) { start, _ => start >= cursor-run.longest };
    for i in first..run.past {
        let entry = located(d, run, i);
        if entry.start > cursor { break; }
        if contains(entry, cursor) && (best < 0 || entry.level < d.entries[best].level) { best = i; }
    }
    best
}

fn nearest(d: Diagnostics&, path: const u8[:], cursor: i64, forward: bool) -> i64 {
    let run .= run_of(d, path);
    guard run else { return -1; }
    if forward {
        let next = first_entry(d, run) { start, _ => start > cursor };
        return if next < run.past { next } else { -1 };
    }
    let next = first_entry(d, run) { start, _ => start >= cursor };
    if next > run.first { next-1 } else { -1 }
}
