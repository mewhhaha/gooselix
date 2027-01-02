// Typed reads from a completed TOML document. A missing member uses -1,
// so nested lookups can propagate absence without manufacturing defaults.
namespace toml;
import loader.toml_tree;
import stdx.token_list;

fn first(t: const Tree&, id: i64) -> i64 {
    if id < 0 || id >= t.entries.len { return -1; }
    t.entries[id].first
}

fn is_table(t: const Tree&, id: i64) -> bool {
    id >= 0 && id < t.entries.len && table(t.entries[id].value)
}

fn is_array(t: const Tree&, id: i64) -> bool {
    id >= 0 && id < t.entries.len && array_kind(t.entries[id].value)
}

// The position of the decoded string in Tree.data. A date is a string, too.
fn string_span(t: const Tree&, id: i64) -> Span, bool {
    if id < 0 || id >= t.entries.len { return Span {}, false; }
    match t.entries[id].value {
        Text s => { return s.at, true; },
        Datetime s => { return s.at, true; },
        _ => { return Span {}, false; },
    }
}

fn is_string(t: const Tree&, id: i64) -> bool {
    let _, found = string_span(t, id);
    found
}

fn text(t: const Tree&, id: i64) -> const u8[:] {
    let at, _ = string_span(t, id);
    t.data[at.start..at.end]
}

fn text(t: const Tree&, id: i64, key: const u8[:]) -> const u8[:] {
    text(t, member(t, id, key))
}

fn flag(t: const Tree&, id: i64) -> i64 {
    if id < 0 || id >= t.entries.len { return -1; }
    match t.entries[id].value { Bool b => if b.v { 1 } else { 0 }, _ => -1, }
}

fn unsigned(t: const Tree&, id: i64, limit: i64 = 9223372036854775807) -> i64 {
    if id < 0 || id >= t.entries.len { return -1; }
    match t.entries[id].value { Integer n => if n.v > limit { -1 } else { max(n.v, -1) }, _ => -1, }
}

// Serde accepts an ordered sequence in the same field order as the
// struct declaration. Map keys must be looked up as decoded components.
fn field(t: const Tree&, id: i64, key: const u8[:], position: i64) -> i64 {
    if !is_array(t, id) { return member(t, id, key); }
    var i = first(t, id);
    for _ in position {
        if i < 0 { return -1; }
        i = t.entries[i].next;
    }
    i
}

fn tokens(t: const Tree&, id: i64, out: u8[>..]&) -> bool {
    if !is_array(t, id) { return false; }
    each(t, id) { item =>
        if !is_string(t, item) { return false; }
        token_list::add(out, text(t, item));
    };
    true
}

fn strings(t: const Tree&, id: i64, out: u8[>..]&, sep: u8) -> bool {
    if !is_array(t, id) { return false; }
    each(t, id) { item =>
        if !is_string(t, item) { return false; }
        if item != first(t, id) { out.push(sep); }
        out.append(text(t, item));
    };
    true
}

fn known_field(fields: const u8[:], key: const u8[:]) -> bool {
    for name in split(fields, ' ') { if key == name { return true; } }
    false
}

fn record(t: const Tree&, id: i64, size: i64, fields: const u8[:] = "") -> bool {
    if is_array(t, id) { return t.entries[id].count <= size; }
    if !is_table(t, id) { return false; }
    if fields.len == 0 { return true; }
    each(t, id) { item => if !known_field(fields, name(t, item)) { return false; } };
    true
}
