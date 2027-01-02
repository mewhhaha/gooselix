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
    id >= 0 && id < t.entries.len && table(t.entries[id].kind)
}

fn is_array(t: const Tree&, id: i64) -> bool {
    id >= 0 && id < t.entries.len && array_kind(t.entries[id].kind)
}

fn is_string(t: const Tree&, id: i64) -> bool {
    if id < 0 || id >= t.entries.len { return false; }
    let kind = t.entries[id].kind;
    kind == Kind.Text || kind == Kind.Datetime
}

fn text(t: const Tree&, id: i64) -> const u8[:] {
    if !is_string(t, id) { return ""; }
    let entry .= t.entries[id];
    t.data[entry.value..entry.value+entry.count]
}

fn text(t: const Tree&, id: i64, key: const u8[:]) -> const u8[:] {
    text(t, member(t, id, key))
}

fn flag(t: const Tree&, id: i64) -> i64 {
    if id < 0 || id >= t.entries.len || t.entries[id].kind != Kind.Bool { return -1; }
    t.entries[id].value
}

fn unsigned(t: const Tree&, id: i64, limit: i64 = 9223372036854775807) -> i64 {
    if id < 0 || id >= t.entries.len || t.entries[id].kind != Kind.Integer { return -1; }
    let n = t.entries[id].value;
    if n < 0 || n > limit { -1 } else { n }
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
    var i = first(t, id);
    while i >= 0 {
        if !is_string(t, i) { return false; }
        token_list::add(out, text(t, i));
        i = t.entries[i].next;
    }
    true
}

fn strings(t: const Tree&, id: i64, out: u8[>..]&, sep: u8) -> bool {
    if !is_array(t, id) { return false; }
    var i = first(t, id);
    while i >= 0 {
        if !is_string(t, i) { return false; }
        if i != first(t, id) { out.push(sep); }
        out.append(text(t, i));
        i = t.entries[i].next;
    }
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
    var i = first(t, id);
    while i >= 0 {
        if !known_field(fields, name(t, i)) { return false; }
        i = t.entries[i].next;
    }
    true
}
