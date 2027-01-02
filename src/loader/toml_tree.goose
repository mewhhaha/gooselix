// helix-term/src/config.rs reads editor settings as toml::Value before
// merging and deserializing them. Keep individual decoded keys here so
// e.g. a quoted dot is a key and can never become a table separator.
namespace toml;
import std;
import loader.toml;
import loader.toml_scalar;
import loader.toml_grammar;
import platform.linux;
import stdx.json_tree;

// Dotted keys and implicit parent tables have different redefinition
// rules. Inline tables are closed once their right brace is consumed.
enum Kind { Implicit, Dotted, Table, Inline, Tables, Array, Text, Datetime, Bool, Integer, Float }
struct Span { start: i64 = 0, end: i64 = 0 }
struct Entry {
    kind: Kind = Kind.Implicit,
    key: i64 = 0, end: i64 = 0,
    first: i64 = -1, last: i64 = -1, next: i64 = -1, count: i64 = 0,
    value: i64 = 0, number: f64 = 0.0,
    depth: i64 = 0,
    // Where the source names this entry and spells its value. A table
    // is spelled by its header, an implicit one by its name.
    name: Span = Span {}, source: Span = Span {},
}

root struct Tree {
    entries: Entry[>..] = [],
    data: u8[>..] = [],
    limit: i64 = 0,
    fault: Fault = Fault {},
}

fn table(kind: Kind) -> bool {
    kind == Kind.Implicit || kind == Kind.Dotted || kind == Kind.Table || kind == Kind.Inline
}

fn array_kind(kind: Kind) -> bool { kind == Kind.Tables || kind == Kind.Array }

fn name(t: const Tree&, id: i64) -> const u8[:] {
    let n .= t.entries[id];
    t.data[n.key..n.end]
}

fn member(t: const Tree&, parent: i64, key: const u8[:]) -> i64 {
    if parent < 0 || parent >= t.entries.len { return -1; }
    var i = t.entries[parent].first;
    while i >= 0 {
        if name(t, i) == key { return i; }
        i = t.entries[i].next;
    }
    -1
}

fn link(t: Tree&, parent: i64, child: i64) {
    let last = t.entries[parent].last;
    if last < 0 { t.entries[parent].first = child; }
    else { t.entries[last].next = child; }
    t.entries[parent].last = child;
    t.entries[parent].count += 1;
    t.entries[child].next = -1;
}

fn new_entry(t: Tree&, parent: i64, key: const u8[:], kind: Kind) -> i64 {
    let id = t.entries.len;
    let depth = if parent < 0 { 0 } else { t.entries[parent].depth+1 };
    if depth > 128 || id >= t.limit/128 || key.len > t.limit-t.data.len { return -1; }
    let at = t.data.len;
    t.data.append(key);
    t.entries.push(Entry { kind: kind, key: at, end: t.data.len, depth: depth, .. });
    if parent >= 0 { link(t, parent, id); }
    id
}

fn named_entry(t: Tree&, parent: i64, key: const u8[:], kind: Kind, span: Span) -> i64 {
    let id = new_entry(t, parent, key, kind);
    if id >= 0 { t.entries[id].name = span; t.entries[id].source = span; }
    id
}

fn duplicate(t: Tree&, at: Span) -> i64 {
    set_fault(t.fault, "duplicate key", "", at.start, at.end);
    -1
}

fn kind_name(kind: Kind) -> const u8[:] {
    match kind {
        Text => "string", Datetime => "datetime", Bool => "boolean", Integer => "integer", Float => "float",
        Tables => "array", Array => "array", Inline => "inline table", _ => "table",
    }
}

fn conflict(t: Tree&, id: i64, inline_path: bool, at: Span) -> i64 {
    let kind = t.entries[id].kind;
    var message: u8[..64] = "duplicate key";
    if (!table(kind) && kind != Kind.Tables) || (kind == Kind.Inline && !inline_path) {
        message.clear();
        format(message, "cannot extend value of type ", kind_name(kind), " with a dotted key");
    }
    set_fault(t.fault, message, "", at.start, at.end);
    -1
}

// at is the position of the path in the source.
fn path_entry(t: Tree&, root: i64, path: const u8[:], header: bool, list: bool, at: i64) -> i64 {
    let inline_path = t.entries[root].kind == Kind.Inline;
    var p = 0;
    var parent = root;
    var key: u8[>..] = [];
    while p < path.len {
        let end = key_end(path, p, '.');
        key.clear();
        let raw = path[p..if end < 0 { path.len } else { end }];
        if !decode_key(raw, key) { return -1; }
        let first = at+p+(raw.len-trim_start(raw).len);
        let span = Span { first, first+trim(raw).len };
        var id = member(t, parent, key);
        if end < 0 {
            if list {
                if id < 0 { id = named_entry(t, parent, key, Kind.Tables, span); }
                else if t.entries[id].kind != Kind.Tables { return duplicate(t, span); }
                return if id < 0 { -1 } else { named_entry(t, id, "", Kind.Table, span) };
            }
            if id < 0 { return named_entry(t, parent, key, if header { Kind.Table } else { Kind.Text }, span); }
            if !header || t.entries[id].kind != Kind.Implicit { return duplicate(t, span); }
            t.entries[id].kind = Kind.Table;
            t.entries[id].name = span;
            return id;
        }
        if id < 0 {
            id = named_entry(t, parent, key, if header { Kind.Implicit } else { Kind.Dotted }, span);
            if id < 0 { return -1; }
        } else {
            let kind = t.entries[id].kind;
            if header && kind == Kind.Tables { id = t.entries[id].last; }
            else if kind == Kind.Inline || !table(kind) || (!header && kind == Kind.Table) {
                return conflict(t, id, inline_path, span);
            }
            else if !header { t.entries[id].kind = Kind.Dotted; }
        }
        parent = id;
        p = end+1;
    }
    -1
}

fn scalar(t: Tree&, id: i64, raw: const u8[:]) -> bool {
    let entry .= t.entries[id];
    if raw[0] == '"' || raw[0] == '\'' {
        entry.kind = Kind.Text;
        entry.value = t.data.len;
        return raw.len <= t.limit-t.data.len && decode(raw, t.data);
    }
    if raw == "true" || raw == "false" {
        entry.kind = Kind.Bool;
        entry.value = if raw == "true" { 1 } else { 0 };
        return true;
    }
    let n, whole = integer(raw);
    if whole { entry.kind = Kind.Integer; entry.value = n; return true; }
    let f, decimal = float_value(raw);
    if decimal { entry.kind = Kind.Float; entry.number = f; return true; }
    entry.kind = Kind.Datetime;
    entry.value = t.data.len;
    return raw.len <= t.limit-t.data.len && datetime(raw, t.data);
}

// The TOML deserializer accepts comments and line breaks around the
// equals sign in an inline table, even though a top-level assignment
// must stay on one line. Dots within the key still follow the key grammar.
fn inline_assignment(body: const u8[:], start: i64) -> i64, i64 {
    var p = start;
    while p < body.len {
        let c = body[p];
        if c == '=' || c == '#' || c == '\n' { break; }
        if c == '"' || c == '\'' {
            p = string_end(body, p);
            if p < 0 { return -1, -1; }
        } else { p += 1; }
    }
    let eq = skip(body, p);
    if eq == body.len || body[eq] != '=' { return -1, -1; }
    return p, skip(body, eq+1);
}

recursive fn parse_value(t: Tree&, id: i64, raw: const u8[:], at: i64) -> bool {
    if id < 0 || raw.len == 0 { return false; }
    t.entries[id].source = Span { at, at+raw.len };
    let map = raw[0] == '{';
    if !map && raw[0] != '[' {
        if !scalar(t, id, raw) { return false; }
        if t.entries[id].kind == Kind.Text || t.entries[id].kind == Kind.Datetime { t.entries[id].count = t.data.len-t.entries[id].value; }
        return true;
    }
    if raw.len < 2 || raw[raw.len-1] != (if map { '}' } else { ']' }) { return false; }
    t.entries[id].kind = if map { Kind.Inline } else { Kind.Array };
    let body = raw[1..raw.len-1];
    var p = skip(body, 0);
    while p >= 0 && p < body.len {
        var child = -1;
        if map {
            let key, start = inline_assignment(body, p);
            if key <= p { return false; }
            child = path_entry(t, id, body[p..key], false, false, at+1+p);
            p = start;
        } else { child = new_entry(t, id, "", Kind.Text); }
        let end = value_end(body, p, true);
        if end <= p { return false; }
        if !parse_value(t, child, body[p..end], at+1+p) { return false; }
        p = advance(body, end);
    }
    p == body.len
}

// A second document in the same tree can be merged by relinking nodes.
// No slice into the byte pool escapes until both documents are complete.
fn document(t: Tree&, text: const u8[:]) -> i64 {
    t.limit = unix::document_limit();
    let fault, grammar = check_grammar(text);
    if grammar { t.fault = fault; return -1; }
    let root = new_entry(t, -1, "", Kind.Table);
    if root < 0 { return -1; }
    t.entries[root].source.end = text.len;
    let id = build(t, root, text, fault);
    if id < 0 || fault.start < 0 { return id; }
    t.fault = fault;
    -1
}

// Report the first fault in document order. Keys and values are decoded
// before their names are compared with those already defined.
fn build(t: Tree&, root: i64, text: const u8[:], fault: Fault) -> i64 {
    var parent = root;
    var r = Reader {};
    while next(text, r, false) {
        if fault.start >= 0 && fault.start <= (if r.header { r.key_end } else { r.end }) { break; }
        let key = text[r.key_start..r.key_end];
        if r.header {
            parent = path_entry(t, root, key, true, r.list, r.key_start);
            if parent < 0 { return -1; }
            let width = if r.list { 2 } else { 1 };
            t.entries[parent].source = Span { r.key_start-width, r.key_end+width };
        } else {
            let id = path_entry(t, parent, key, false, false, r.key_start);
            if !parse_value(t, id, text[r.start..r.end], r.start) { return -1; }
        }
    }
    if fault.start < 0 && r.error { return -1; }
    root
}

// helix-loader/src/lib.rs::merge_toml_values removes the first matching
// named array element and moves its merged value to the end of the array.
fn take_named(t: Tree&, parent: i64, item: i64) -> i64 {
    if !table(t.entries[item].kind) { return -1; }
    let key = member(t, item, "name");
    if key < 0 || t.entries[key].kind != Kind.Text { return -1; }
    let tag = t.entries[key];
    var prev = -1;
    var i = t.entries[parent].first;
    while i >= 0 {
        let other = member(t, i, "name");
        if other >= 0 {
            let candidate = t.entries[other];
            if candidate.kind == Kind.Text && candidate.count == tag.count &&
               t.data[candidate.value..candidate.value+candidate.count] == t.data[tag.value..tag.value+tag.count] {
                let next = t.entries[i].next;
                if prev < 0 { t.entries[parent].first = next; }
                else { t.entries[prev].next = next; }
                if next < 0 { t.entries[parent].last = prev; }
                t.entries[parent].count -= 1;
                return i;
            }
        }
        prev = i;
        i = t.entries[i].next;
    }
    -1
}

// Both documents belong to t. Consume right and leave the result at
// left, preserving left's siblings even when replacing an entire value.
recursive fn merge(t: Tree&, left: i64, right: i64, depth: i64) {
    let a = t.entries[left].kind;
    let b = t.entries[right].kind;
    let map = table(a) && table(b);
    if depth <= 0 || (!map && !(array_kind(a) && array_kind(b))) {
        var replacement = t.entries[right];
        replacement.next = t.entries[left].next;
        t.entries[left] = replacement;
        return;
    }
    var i = t.entries[right].first;
    while i >= 0 {
        let next = t.entries[i].next;
        let old = if map { member(t, left, name(t, i)) } else { take_named(t, left, i) };
        if old < 0 { link(t, left, i); }
        else {
            merge(t, old, i, depth-1);
            if !map { link(t, left, old); }
        }
        i = next;
    }
}

// toml::Table is a BTreeMap. Its order decides which of several faults
// is reported and how the bindings of a custom prefix are listed.
recursive fn sort_tables(t: Tree&, id: i64) {
    if table(t.entries[id].kind) { sort_members(t, id); }
    var i = t.entries[id].first;
    while i >= 0 {
        sort_tables(t, i);
        i = t.entries[i].next;
    }
}

fn sort_members(t: Tree&, id: i64) {
    var ids: i64[>..] = [];
    var i = t.entries[id].first;
    while i >= 0 { ids.push(i); i = t.entries[i].next; }
    sort(ids) { a, b => compare(name(t, a), name(t, b)) < 0 };
    t.entries[id].first = -1;
    t.entries[id].last = -1;
    t.entries[id].count = 0;
    for child in ids { link(t, id, child); }
}

fn decoded(t: const Tree&, entry: const Entry&) -> json::WireValue {
    if entry.kind == Kind.Text || entry.kind == Kind.Datetime {
        return json::WireValue.Str { s: t.data[entry.value..entry.value+entry.count] };
    }
    if entry.kind == Kind.Integer { return json::WireValue.Int { v: entry.value }; }
    if entry.kind == Kind.Float { return json::WireValue.Num { v: entry.number }; }
    if entry.kind == Kind.Bool { return json::WireValue.Bool { v: entry.value != 0 }; }
    if array_kind(entry.kind) { return json::WireValue.Arr { count: entry.count }; }
    json::WireValue.Obj { count: entry.count }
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
