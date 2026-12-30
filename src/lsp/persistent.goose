// helix-view/src/handlers/lsp.rs preserves each unchanged persistent source
// in the coordinates already mapped through local edits. Exactly compare an
// aligned prefix, then match the remaining diagnostics in bounded turns.
// Sorting by severity and start with stable ties is equivalent to draining
// one FIFO for every (source, severity, start) in the old wire order.
namespace svc;

import dictionary;
import lsp.incoming;
import lsp.reports;

struct SourceKey {
    source: i64, severity: i64, start: lsp::Position,
}
fn hash(k: SourceKey) -> u64 {
    hash_mix((k.source as! u64) ^ hash_mix((k.severity as! u64) ^
        hash_mix((k.start.line as! u64) ^ hash_mix(k.start.character as! u64))))
}
struct ItemList { head: i32 = -1, tail: i32 = -1 }
struct SourceLink { node: i32, next: i32 = -1 }
struct SourceCount { a: i64, b: i64, missing: i64 = 0, present: bool = false, changed: bool = false }
struct Comparison {
    ticket: i64 = 0, generation: i64 = 0, next: i64 = 0, ordinal: i64 = 0,
    cursor: i64 = 1, paired: bool = true, done: bool = false, remap: bool = false,
}
var comparison = Comparison {};
var compared_sources: SourceCount[>..] = [];
var compared_items = dictionary<SourceKey,ItemList> {};
var source_links: SourceLink[>..] = [];
var kept_sources: u8[>..] = [];

fn track_source(item: json::Node?, persistent: const u8[:]) -> i64 {
    let source = rpc::string(item, "source");
    for &name, i in compared_sources {
        if source == persistent[name.a..name.b] { name.present = true; return i; }
    }
    comparison.remap = true;
    -1
}

fn source_key(item: json::Node?, persistent: const u8[:]) -> SourceKey {
    let source = track_source(item, persistent);
    if source < 0 { return SourceKey { -1, 0, lsp::Position {} }; }
    let range = lsp::read_range(json::member(item, "range"));
    SourceKey { source, rpc::integer(item, "severity"), range.start }
}

fn add_source_item(index: i64, persistent: const u8[:]) {
    let key = source_key(incoming::node(index), persistent);
    if key.source < 0 || compared_sources[key.source].changed { return; }
    let queue .= compared_items.get_or_insert(key, ItemList {});
    let next = source_links.len as i32;
    if queue.tail >= 0 { source_links[queue.tail].next = next; }
    else { queue.head = next; }
    queue.tail = next;
    source_links.push(SourceLink { node: index as i32, .. });
    compared_sources[key.source].missing++;
}

fn compare_item(item: json::Node?, persistent: const u8[:]) -> bool {
    let key = source_key(item, persistent);
    if comparison.paired {
        let other .= incoming::node(comparison.next);
        if key != source_key(other, persistent) { return false; }
        if key.source >= 0 && !same_diagnostic(item, other) { compared_sources[key.source].changed = true; }
        return true;
    }
    if key.source < 0 || compared_sources[key.source].changed { return true; }
    let queue .= compared_items.get(key);
    if queue && queue.head >= 0 {
        let row = source_links[queue.head];
        queue.head = row.next;
        if same_diagnostic(item, incoming::node(row.node)) {
            compared_sources[key.source].missing--;
            return true;
        }
    }
    compared_sources[key.source].changed = true;
    true
}

// Raw offsets always refer to the unmodified frame, including commas and
// inter-element whitespace. Comparing delimiters prevents partial matches
// on e.g. numeric literals. Keep a cursor only, never a borrow across polls.
fn compare_previous(old: const u8[:], body: const u8[:], persistent: const u8[:]) -> bool {
    var reader = json::reader(old);
    reader.pos = comparison.cursor;
    if json::peek(reader) == ']' { comparison.cursor = old.len; return false; }
    if comparison.paired {
        let i = comparison.ordinal;
        let a = incoming::report_offsets[i] as i64;
        let b = if i + 1 == incoming::report_offsets.len { body.len }
                else { incoming::report_offsets[i + 1] as i64 };
        let end = reader.pos + b - a;
        if end <= old.len && body[a..b] == old[reader.pos..end] {
            let _ = track_source(incoming::node(comparison.next), persistent);
            comparison.cursor = end;
            return true;
        }
    }
    let at = reader.pos;
    json::skip(reader);
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let item, error = json::parse(old[at..reader.pos], nodes, strings);
    if error.len != 0 || reader.error.len > 0 {
        for &source in compared_sources { source.changed = true; }
        comparison.cursor = old.len;
        return false;
    }
    if !compare_item(item, persistent) { return false; }
    comparison.cursor = if json::peek(reader) == ',' { reader.pos + 1 } else { old.len };
    true
}

fn compare_reports(d: Report, body: const u8[:], persistent: const u8[:], deadline_ns: i64) -> bool {
    if comparison.ticket != incoming::reader.ticket || comparison.generation != d.generation {
        comparison = Comparison { ticket: incoming::reader.ticket, generation: d.generation,
                                  next: incoming::reader.report + 1, .. };
        source_links.clear();
        if compared_items.count != 0 { compared_items.clear(); }
        compared_sources.clear();
        kept_sources.clear();
        var offset = 0;
        for name in split(persistent, 0) {
            if name.len > 0 { compared_sources.push(SourceCount { a: offset, b: offset + name.len, .. }); }
            offset += name.len + 1;
        }
    }
    if comparison.done { return true; }
    let old = report_body(d);
    var step = 0;
    while comparison.next >= 0 {
        if comparison.paired && (comparison.cursor >= old.len || !compare_previous(old, body, persistent)) {
            comparison.paired = false;
        }
        if !comparison.paired { add_source_item(comparison.next, persistent); }
        comparison.next = incoming::following(comparison.next);
        comparison.ordinal++;
        step++;
        if step == 32 {
            if clock_ns() >= deadline_ns { return false; }
            step = 0;
        }
    }
    comparison.paired = false;
    while comparison.cursor < old.len {
        let _ = compare_previous(old, body, persistent);
        step++;
        if step == 32 {
            if clock_ns() >= deadline_ns { return false; }
            step = 0;
        }
    }
    for source in compared_sources {
        if source.changed || source.missing != 0 { comparison.remap = true; continue; }
        if !source.present { continue; }
        if kept_sources.len > 0 { kept_sources.push(0); }
        kept_sources.append(persistent[source.a..source.b]);
    }
    comparison.done = true;
    true
}
