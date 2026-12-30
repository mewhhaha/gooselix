// helix-core/src/diagnostic.rs
namespace diagnostic;

import std;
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
    for name in split(sources, 0) { if name == source { return true; } }
    false
}

// Push and pull diagnostics must not clear one another. Keep the provider
// (server and optional identifier) and document as separate namespaces.
fn replace_provider(d: Diagnostics&, path: const u8[:], server: i64, identifier: const u8[:],
                    fresh: const Diagnostics&, unchanged: const u8[:] = "") {
    var retained = Diagnostics {};
    fn copy(src: const Diagnostics&, entry: Diagnostic) {
        var next = entry;
        next.identifier = store(retained, field(src, entry.identifier));
        next.path = store(retained, field(src, entry.path));
        next.message = store(retained, field(src, entry.message));
        next.source = store(retained, field(src, entry.source));
        next.code = store(retained, field(src, entry.code));
        next.data = store(retained, field(src, entry.data));
        retained.entries.push(next);
    }
    for entry in d.entries {
        if entry.server == server && field(d, entry.identifier) == identifier &&
           field(d, entry.path) == path && !includes(unchanged, field(d, entry.source)) { continue; }
        copy(d, entry);
    }
    for entry in fresh.entries { copy(fresh, entry); }
    clear(d);
    d.entries.append(retained.entries);
    d.data.append(retained.data);
    sort(d.entries) { a, b =>
        a.start < b.start || (a.start == b.start &&
          (a.end < b.end || (a.end == b.end && a.level < b.level)))
    };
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
