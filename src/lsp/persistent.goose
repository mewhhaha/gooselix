// helix-view/src/handlers/lsp.rs preserves each unchanged persistent source
// in the coordinates already mapped through local edits. Exactly compare an
// aligned prefix, then match the remaining diagnostics in bounded turns.
// Sorting by severity and start with stable ties is equivalent to draining
// one FIFO for every (source, severity, start) in the old wire order.
namespace svc;

import dictionary;
import stdx.token_list;
import lsp.incoming;
import lsp.report_values;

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
    checked: i64 = 0, base: i64 = -1, reading: bool = false, comparing: i64 = -1,
}
var comparison = Comparison {};
var compared_sources: SourceCount[>..] = [];
var compared_items = dictionary<SourceKey, ItemList> {};
var source_links: SourceLink[>..] = [];
var kept_sources: u8[>..] = [];

fn track_source(item: json::WireNode?, persistent: const u8[:]) -> i64 {
    let source, present = json::as_string(json::member(item, "source"));
    if present {
        for &name, i in compared_sources {
            if source == persistent[name.a..name.b] { name.present = true; return i; }
        }
    }
    comparison.remap = true;
    -1
}

fn source_key(item: json::WireNode?, persistent: const u8[:]) -> SourceKey {
    let source = track_source(item, persistent);
    if source < 0 { return SourceKey { -1, 0, lsp::Position {} }; }
    let range = lsp::read_range(json::member(item, "range"));
    SourceKey { source, rpc::integer(item, "severity", MISSING_LEVEL), range.start }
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

enum Compared { Pending, Next, Reorder }

// Drain a reordered item only once, even if comparing its nested data
// takes several turns. Both decoder arenas belong to this ticket until
// the comparison finishes or the frame is restarted.
fn compare_item(item: json::WireNode?, persistent: const u8[:], deadline_ns: i64) -> Compared {
    if comparison.comparing < 0 {
        let key = source_key(item, persistent);
        var index = comparison.next;
        if comparison.paired && key != source_key(incoming::node(index), persistent) { return Compared.Reorder; }
        if key.source < 0 || compared_sources[key.source].changed { return Compared.Next; }
        if !comparison.paired {
            let queue .= compared_items.get(key);
            if !(queue && queue.head >= 0) {
                compared_sources[key.source].changed = true;
                return Compared.Next;
            }
            let row = source_links[queue.head];
            queue.head = row.next;
            index = row.node;
        }
        if !report_values::begin(item, incoming::node(index)) {
            compared_sources[key.source].changed = true;
            return Compared.Next;
        }
        comparison.comparing = key.source;
    }
    let result = report_values::resume(deadline_ns);
    if result == report_values::Result.Pending { return Compared.Pending; }
    let source .= compared_sources[comparison.comparing];
    if result == report_values::Result.Different { source.changed = true; }
    else if !comparison.paired { source.missing--; }
    comparison.comparing = -1;
    Compared.Next
}

// Offsets refer to the unmodified array, including commas and whitespace.
// The old array can move when another server publishes. Only the cursor,
// never a borrowed slice, survives the end of a poll.
fn compare_previous(old: const u8[:], body: const u8[:], persistent: const u8[:],
                    deadline_ns: i64) -> Compared {
    while comparison.cursor < old.len {
        let start = comparison.cursor;
        let end = min(start + incoming::QUANTUM, old.len);
        let next = json::skip_space(old[..end], start);
        if next < end && old[next] == ',' { comparison.cursor = next + 1; continue; }
        comparison.cursor = next;
        if next < end { break; }
        if clock_ns() >= deadline_ns { return Compared.Pending; }
    }
    let at = comparison.cursor;
    if at == old.len || old[at] == ']' {
        comparison.cursor = old.len;
        return Compared.Reorder;
    }
    if comparison.paired && !comparison.reading {
        let offsets = incoming::packet.report_offsets[..];
        let i = comparison.ordinal;
        let a = offsets[i] as i64;
        let b = if i + 1 == offsets.len { body.len } else { offsets[i + 1] as i64 };
        if at + b - a <= old.len {
            while comparison.checked < b - a {
                let p = comparison.checked;
                let end = min(p + incoming::QUANTUM, b - a);
                if body[a + p..a + end] != old[at + p..at + end] { break; }
                comparison.checked = end;
                if end < b - a && clock_ns() >= deadline_ns { return Compared.Pending; }
            }
            if comparison.checked == b - a {
                let _ = track_source(incoming::node(comparison.next), persistent);
                comparison.cursor = at + b - a;
                comparison.checked = 0;
                return Compared.Next;
            }
        }
    }
    if !comparison.reading {
        comparison.base = incoming::begin_item(comparison.base, at, old.len);
        comparison.reading = true;
        comparison.checked = 0;
    }
    let result = incoming::decode(incoming::prior, old[comparison.base..], deadline_ns);
    if result == incoming::Result.Pending { return Compared.Pending; }
    if result != incoming::Result.Ready || incoming::prior_nodes.len == 0 {
        for &source in compared_sources { source.changed = true; }
        comparison.cursor = old.len;
        return Compared.Reorder;
    }
    // A changed sort key switches to per-source queues. Keep this item
    // decoded until the remaining incoming items have been indexed.
    let compared = compare_item(incoming::prior_nodes[0], persistent, deadline_ns);
    if compared != Compared.Next { return compared; }
    comparison.cursor = comparison.base + incoming::prior.state.pos;
    comparison.reading = false;
    Compared.Next
}

fn compare_reports(d: Report, body: const u8[:], persistent: const u8[:], deadline_ns: i64) -> bool {
    if comparison.ticket != incoming::packet.state.ticket || comparison.generation != d.generation {
        comparison = Comparison { ticket: incoming::packet.state.ticket, generation: d.generation,
                                  next: incoming::first(incoming::packet.state.report), .. };
        source_links.clear();
        if compared_items.count != 0 { compared_items.clear(); }
        compared_sources.clear();
        kept_sources.clear();
        var offset = 0;
        while offset < persistent.len {
            let start = offset;
            let name = token_list::next(persistent, offset);
            compared_sources.push(SourceCount { a: start, b: start + name.len, .. });
        }
    }
    if comparison.done { return true; }
    let old = report_body(d);
    var step = 0;
    var start = comparison.cursor;
    while comparison.next >= 0 {
        if comparison.paired {
            let status = compare_previous(old, body, persistent, deadline_ns);
            if status == Compared.Pending { return false; }
            if status == Compared.Reorder { comparison.paired = false; }
        }
        if !comparison.paired { add_source_item(comparison.next, persistent); }
        comparison.next = incoming::following(comparison.next);
        comparison.ordinal++;
        step++;
        if step == 32 || comparison.cursor - start >= incoming::QUANTUM {
            if clock_ns() >= deadline_ns { return false; }
            step = 0;
            start = comparison.cursor;
        }
    }
    comparison.paired = false;
    while comparison.cursor < old.len {
        if compare_previous(old, body, persistent, deadline_ns) == Compared.Pending { return false; }
        step++;
        if step == 32 || comparison.cursor - start >= incoming::QUANTUM {
            if clock_ns() >= deadline_ns { return false; }
            step = 0;
            start = comparison.cursor;
        }
    }
    for source in compared_sources {
        if source.changed || source.missing != 0 { comparison.remap = true; continue; }
        if !source.present { continue; }
        token_list::add(kept_sources, persistent[source.a..source.b]);
    }
    comparison.done = true;
    true
}
