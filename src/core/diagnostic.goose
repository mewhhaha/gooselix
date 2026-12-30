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

fn precedes(a: Diagnostic, b: Diagnostic) -> bool {
    a.start < b.start || (a.start == b.start &&
        (a.end < b.end || (a.end == b.end && a.level < b.level)))
}

fn order(d: Diagnostics&) {
    // The usual case is one provider publishing in source order. The
    // positions mapped through normal insertions also remain monotonic.
    for i in 1..d.entries.len {
        if precedes(d.entries[i], d.entries[i - 1]) {
            sort(d.entries) { a, b => precedes(a, b) };
            break;
        }
    }
}

// Push and pull diagnostics must not clear one another. Keep the provider
// (server and optional identifier) and document as separate namespaces.
fn replace_provider(d: Diagnostics&, path: const u8[:], server: i64, identifier: const u8[:],
                    fresh: const Diagnostics&, unchanged: const u8[:] = "") {
    var retained = Diagnostics {};
    var headers = dictionary<u64,i64> {};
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
    for entry in d.entries {
        if entry.server == server && field(d, entry.identifier) == identifier &&
           field(d, entry.path) == path && !includes(unchanged, field(d, entry.source)) { continue; }
        if !copy(d, entry, 0) { return; }
    }
    if retained.entries.len == 0 && unchanged.len == 0 {
        if fresh.data.len > limit || fresh.entries.len > limit / 192 { return; }
        clear(d);
        d.entries.append(fresh.entries);
        if fresh.entries.len > 0 { d.data.append(fresh.data); }
    } else {
        for entry in fresh.entries {
            if includes(unchanged, field(fresh, entry.source)) { continue; }
            if !copy(fresh, entry, 1) { return; }
        }
        clear(d);
        d.entries.append(retained.entries);
        d.data.append(retained.data);
    }
    order(d);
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
