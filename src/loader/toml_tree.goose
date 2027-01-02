// helix-term/src/config.rs reads editor settings as toml::Value before
// merging and deserializing them. Keep individual decoded keys here so
// e.g. a quoted dot is a key and can never become a table separator.
namespace toml;
import std;
import dictionary;
import platform.linux;
import stdx.json_tree;

// Offsets in the source or in Tree.data, which are both below 4 GiB.
struct Span { start: i32 = 0, end: i32 = 0 }
fn span(start: i64, end: i64) -> Span { Span { start as i32, end as i32 } }

// Dotted keys and implicit parent tables have different redefinition
// rules. Inline tables are closed once their right brace is consumed.
enum Value {
    Implicit, Dotted, Table, Inline,
    Tables, Array,
    Text { at: Span }, Datetime { at: Span },
    Bool { v: bool }, Integer { v: i64 }, Float { v: f64 },
}

// The links are positions in Tree.entries, or -1 without an entry.
struct Entry {
    value: Value = Value.Implicit,
    key: Span = Span {},
    first: i32 = -1, last: i32 = -1, next: i32 = -1, count: i32 = 0,
    depth: i32 = 0,
    // Where the source names this entry and spells its value. A table
    // is spelled by its header, an implicit one by its name.
    name: Span = Span {}, source: Span = Span {},
}

struct Fault {
    start: i64 = -1,
    end: i64 = -1,
    message: u8[..256] = "",
}

// Two documents can share a tree, which merge() needs.
root struct Tree {
    entries: Entry[>..] = [],
    data: u8[>..] = [],
    fault: Fault = Fault {},
}

fn table(value: Value) -> bool {
    match value { Implicit => true, Dotted => true, Table => true, Inline => true, _ => false, }
}

fn array_kind(value: Value) -> bool { value == Value.Tables || value == Value.Array }

inline fn name(t: const Tree&, id: i64) -> const u8[:] {
    let key = t.entries[id].key;
    t.data[key.start..key.end]
}

fn member(t: const Tree&, parent: i64, key: const u8[:]) -> i64 {
    if parent < 0 || parent >= t.entries.len { return -1; }
    each(t, parent) { id => if name(t, id) == key { return id; } };
    -1
}

// Runs F on the members of a table or the items of an array.
inline fn each<F>(t: const Tree&, parent: i64) {
    if parent < 0 { return; }
    var id: i64 = t.entries[parent].first;
    while id >= 0 {
        let next = t.entries[id].next;
        F(id);
        id = next;
    }
}

fn link(t: Tree&, parent: i64, child: i64) {
    let owner .= t.entries[parent];
    if owner.last < 0 { owner.first = child as i32; } else { t.entries[owner.last].next = child as i32; }
    owner.last = child as i32;
    owner.count++;
    t.entries[child].next = -1;
}

fn new_entry(t: Tree&, parent: i64, key: const u8[:], value: Value, at: Span = Span {}) -> i64 {
    let id = t.entries.len;
    let depth = if parent < 0 { 0 } else { t.entries[parent].depth+1 };
    let limit = unix::document_limit();
    if depth > 128 || id >= limit/128 || key.len > limit-t.data.len { return -1; }
    let start = t.data.len;
    t.data.append(key);
    t.entries.push(Entry { value: value, key: span(start, t.data.len), depth: depth, name: at, source: at, .. });
    if parent >= 0 { link(t, parent, id); }
    id
}

// helix-loader/src/lib.rs::merge_toml_values removes the first matching
// named array element and moves its merged value to the end of the array.
fn take_named(t: Tree&, parent: i64, item: i64) -> i64 {
    if !table(t.entries[item].value) { return -1; }
    let tag = member(t, item, "name");
    if !plain_string(t, tag) { return -1; }
    var prev = -1;
    each(t, parent) { id =>
        let other = member(t, id, "name");
        if plain_string(t, other) && text(t, other) == text(t, tag) {
            let next = t.entries[id].next;
            let owner .= t.entries[parent];
            if prev < 0 { owner.first = next; } else { t.entries[prev].next = next; }
            if next < 0 { owner.last = prev as i32; }
            owner.count--;
            return id;
        }
        prev = id;
    };
    -1
}

// A string which is not a date.
fn plain_string(t: const Tree&, id: i64) -> bool {
    if id < 0 { return false; }
    match t.entries[id].value { Text => true, _ => false, }
}

// Both documents belong to t. Consume right and leave the result at
// left, preserving left's siblings even when replacing an entire value.
recursive fn merge(t: Tree&, left: i64, right: i64, depth: i64) {
    let a = t.entries[left].value;
    let b = t.entries[right].value;
    let map = table(a) && table(b);
    if depth <= 0 || (!map && !(array_kind(a) && array_kind(b))) {
        var replacement = t.entries[right];
        replacement.next = t.entries[left].next;
        t.entries[left] = replacement;
        return;
    }
    // The items of an empty list cannot have the name of another one.
    let fresh = !map && t.entries[left].count == 0 && unique_names(t, right);
    var id: i64 = t.entries[right].first;
    while id >= 0 {
        let next = t.entries[id].next;
        let old = if map { member(t, left, name(t, id)) } else if fresh { -1 } else { take_named(t, left, id) };
        if old < 0 { link(t, left, id); }
        else {
            merge(t, old, id, depth-1);
            if !map { link(t, left, old); }
        }
        id = next;
    }
}

// Whether no two items of a list have the same name, as in most files.
fn unique_names(t: const Tree&, list: i64) -> bool {
    var seen = dictionary<const u8[:], bool> {};
    each(t, list) { id =>
        let tag = member(t, id, "name");
        if plain_string(t, tag) && !seen.insert(text(t, tag), true) { return false; }
    };
    true
}

// toml::Table is a BTreeMap. Its order decides which of several faults
// is reported and how the bindings of a custom prefix are listed.
recursive fn sort_tables(t: Tree&, id: i64) {
    if table(t.entries[id].value) { sort_members(t, id); }
    var i = t.entries[id].first;
    while i >= 0 {
        sort_tables(t, i);
        i = t.entries[i].next;
    }
}

fn sort_members(t: Tree&, id: i64) {
    var ids: i64[>..] = [];
    var sorted = true;
    each(t, id) { child =>
        if ids.len > 0 && compare(name(t, ids[ids.len-1]), name(t, child)) > 0 { sorted = false; }
        ids.push(child);
    };
    if sorted { return; }
    sort(ids) { a, b => compare(name(t, a), name(t, b)) < 0 };
    let owner .= t.entries[id];
    owner.first = -1;
    owner.last = -1;
    owner.count = 0;
    for child in ids { link(t, id, child); }
}

fn decoded(t: const Tree&, entry: const Entry&) -> json::WireValue {
    match entry.value {
        Text s => json::WireValue.Str { s: t.data[s.at.start..s.at.end] },
        Datetime s => json::WireValue.Str { s: t.data[s.at.start..s.at.end] },
        Integer n => json::WireValue.Int { v: n.v },
        Float n => json::WireValue.Num { v: n.v },
        Bool b => json::WireValue.Bool { v: b.v },
        Tables => json::WireValue.Arr { count: entry.count },
        Array => json::WireValue.Arr { count: entry.count },
        _ => json::WireValue.Obj { count: entry.count },
    }
}

// Reuse the editor's typed option visitor without serializing and
// reparsing JSON. All strings borrow the completed tree's byte pool.
fn values(t: const Tree&, out: json::WireNode[>..]&) {
    for &entry, i in t.entries {
        out.push(json::WireNode { next: null, first: null, key: name(t, i), val: decoded(t, entry) });
    }
    for &entry, i in t.entries {
        if entry.first >= 0 { out[i].first .= out[entry.first]; }
        if entry.next >= 0 { out[i].next .= out[entry.next]; }
    }
}
