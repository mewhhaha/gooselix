// helix-term/src/config.rs reads editor settings as toml::Value before
// merging and deserializing them. Keep individual decoded keys here so
// e.g. a quoted dot is a key and can never become a table separator.
namespace toml;
import std;
import loader.toml;
import loader.toml_scalar;
import platform.linux;
import stdx.json_tree;

// Dotted keys and implicit parent tables have different redefinition
// rules. Inline tables are closed once their right brace is consumed.
enum Kind { Implicit, Dotted, Table, Inline, Tables, Array, Text, Datetime, Bool, Integer, Float }
struct Entry {
    kind: Kind = Kind.Implicit,
    key: i64 = 0, end: i64 = 0,
    first: i64 = -1, last: i64 = -1, next: i64 = -1, count: i64 = 0,
    value: i64 = 0, number: f64 = 0.0,
    depth: i64 = 0,
}

root struct Tree {
    entries: Entry[>..] = [],
    data: u8[>..] = [],
    limit: i64 = 0,
    error: i64 = 0,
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
        if name(t,i) == key { return i; }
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
    if depth > 128 || id >= t.limit/96 || key.len > t.limit-t.data.len { return -1; }
    let at = t.data.len;
    t.data.append(key);
    t.entries.push(Entry { kind: kind, key: at, end: t.data.len, depth: depth, .. });
    if parent >= 0 { link(t,parent,id); }
    id
}

fn path_entry(t: Tree&, root: i64, path: const u8[:], header: bool, list: bool) -> i64 {
    var p = 0;
    var parent = root;
    var key: u8[>..] = [];
    while p < path.len {
        let end = key_end(path,p,'.');
        key.clear();
        if !decode_key(path[p..if end < 0 { path.len } else { end }],key) { return -1; }
        var id = member(t,parent,key);
        if end < 0 {
            if list {
                if id < 0 { id = new_entry(t,parent,key,Kind.Tables); }
                if id < 0 || t.entries[id].kind != Kind.Tables { return -1; }
                return new_entry(t,id,"",Kind.Table);
            }
            if id < 0 { return new_entry(t,parent,key,if header { Kind.Table } else { Kind.Text }); }
            if !header || t.entries[id].kind != Kind.Implicit { return -1; }
            t.entries[id].kind = Kind.Table;
            return id;
        }
        if id < 0 {
            id = new_entry(t,parent,key,if header { Kind.Implicit } else { Kind.Dotted });
            if id < 0 { return -1; }
        } else {
            let kind = t.entries[id].kind;
            if header && kind == Kind.Tables { id = t.entries[id].last; }
            else if kind == Kind.Inline || !table(kind) || (!header && kind == Kind.Table) { return -1; }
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
        return raw.len <= t.limit-t.data.len && decode(raw,t.data);
    }
    if raw == "true" || raw == "false" {
        entry.kind = Kind.Bool;
        entry.value = if raw == "true" { 1 } else { 0 };
        return true;
    }
    let n,whole = integer(raw);
    if whole { entry.kind = Kind.Integer; entry.value = n; return true; }
    let f,decimal = float_value(raw);
    if decimal { entry.kind = Kind.Float; entry.number = f; return true; }
    entry.kind = Kind.Datetime;
    entry.value = t.data.len;
    return raw.len <= t.limit-t.data.len && datetime(raw,t.data);
}

// The TOML deserializer accepts comments and line breaks around the
// equals sign in an inline table, even though a top-level assignment
// must stay on one line. Dots within the key still follow the key grammar.
fn inline_assignment(body: const u8[:], start: i64) -> i64,i64 {
    var p = start;
    while p < body.len {
        let c = body[p];
        if c == '=' || c == '#' || c == '\n' { break; }
        if c == '"' || c == '\'' {
            p = string_end(body,p);
            if p < 0 { return -1,-1; }
        } else { p += 1; }
    }
    let eq = skip(body,p);
    if eq == body.len || body[eq] != '=' { return -1,-1; }
    return p,skip(body,eq+1);
}

recursive fn parse_value(t: Tree&, id: i64, raw: const u8[:]) -> bool {
    if id < 0 || raw.len == 0 { return false; }
    let map = raw[0] == '{';
    if !map && raw[0] != '[' {
        if !scalar(t,id,raw) { return false; }
        if t.entries[id].kind == Kind.Text || t.entries[id].kind == Kind.Datetime { t.entries[id].count = t.data.len-t.entries[id].value; }
        return true;
    }
    if raw.len < 2 || raw[raw.len-1] != (if map { '}' } else { ']' }) { return false; }
    t.entries[id].kind = if map { Kind.Inline } else { Kind.Array };
    let body = raw[1..raw.len-1];
    var p = skip(body,0);
    while p >= 0 && p < body.len {
        var child = -1;
        if map {
            let key,start = inline_assignment(body,p);
            if key <= p { return false; }
            child = path_entry(t,id,body[p..key],false,false);
            p = start;
        } else { child = new_entry(t,id,"",Kind.Text); }
        let end = value_end(body,p,true);
        if end <= p { return false; }
        if !parse_value(t,child,body[p..end]) { return false; }
        p = advance(body,end);
    }
    p == body.len
}

// A second document in the same tree can be merged by relinking nodes.
// No slice into the byte pool escapes until both documents are complete.
fn document(t: Tree&, text: const u8[:]) -> i64 {
    t.limit = unix::document_limit();
    let root = new_entry(t,-1,"",Kind.Table);
    if root < 0 { return -1; }
    var parent = root;
    var r = Reader {};
    while next(text,r,false) {
        t.error = r.key_start;
        let key = text[r.key_start..r.key_end];
        if r.header {
            parent = path_entry(t,root,key,true,r.list);
            if parent < 0 || parent >= t.entries.len { return -1; }
        } else {
            let id = path_entry(t,parent,key,false,false);
            if !parse_value(t,id,text[r.start..r.end]) { return -1; }
        }
    }
    if r.error { t.error = r.pos; return -1; }
    root
}

// helix-loader/src/lib.rs::merge_toml_values removes the first matching
// named array element and moves its merged value to the end of the array.
fn take_named(t: Tree&, parent: i64, item: i64) -> i64 {
    if !table(t.entries[item].kind) { return -1; }
    let key = member(t,item,"name");
    if key < 0 || t.entries[key].kind != Kind.Text { return -1; }
    let tag = t.entries[key];
    var prev = -1;
    var i = t.entries[parent].first;
    while i >= 0 {
        let other = member(t,i,"name");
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
        let old = if map { member(t,left,name(t,i)) } else { take_named(t,left,i) };
        if old < 0 { link(t,left,i); }
        else {
            merge(t,old,i,depth-1);
            if !map { link(t,left,old); }
        }
        i = next;
    }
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
    for &entry,i in t.entries {
        out.push(json::WireNode { next: null, first: null, key: name(t,i), val: decoded(t,entry) });
    }
    for &entry,i in t.entries {
        if entry.first >= 0 { out[i].first .= out[entry.first]; }
        if entry.next >= 0 { out[i].next .= out[entry.next]; }
    }
}
