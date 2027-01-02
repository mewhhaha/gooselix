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
root struct ComparedReports {
    state: Comparison = Comparison {},
    sources: SourceCount[>..] = [],
    items: dictionary<SourceKey, ItemList> = dictionary<SourceKey, ItemList> {},
    links: SourceLink[>..] = [],
    kept: u8[>..] = [],
}
var comparing = ComparedReports {};

fn track_source(item: json::WireNode?, persistent: const u8[:]) -> i64 {
    let source, present = json::as_string(json::member(item, "source"));
    if present {
        for &name, i in comparing.sources {
            if source == persistent[name.a..name.b] { name.present = true; return i; }
        }
    }
    comparing.state.remap = true;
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
    if key.source < 0 || comparing.sources[key.source].changed { return; }
    let queue .= comparing.items.get_or_insert(key, ItemList {});
    let next = comparing.links.len as i32;
    if queue.tail >= 0 { comparing.links[queue.tail].next = next; }
    else { queue.head = next; }
    queue.tail = next;
    comparing.links.push(SourceLink { node: index as i32, .. });
    comparing.sources[key.source].missing++;
}

enum Compared { Pending, Next, Reorder }

// Drain a reordered item only once, even if comparing its nested data
// takes several turns. Both decoder arenas belong to this ticket until
// the comparison finishes or the frame is restarted.
fn compare_item(item: json::WireNode?, persistent: const u8[:], deadline_ns: i64) -> Compared {
    if comparing.state.comparing < 0 {
        let key = source_key(item, persistent);
        var index = comparing.state.next;
        if comparing.state.paired && key != source_key(incoming::node(index), persistent) { return Compared.Reorder; }
        if key.source < 0 || comparing.sources[key.source].changed { return Compared.Next; }
        if !comparing.state.paired {
            let queue .= comparing.items.get(key);
            if !(queue && queue.head >= 0) {
                comparing.sources[key.source].changed = true;
                return Compared.Next;
            }
            let row = comparing.links[queue.head];
            queue.head = row.next;
            index = row.node;
        }
        if !report_values::begin(item, incoming::node(index)) {
            comparing.sources[key.source].changed = true;
            return Compared.Next;
        }
        comparing.state.comparing = key.source;
    }
    let result = report_values::resume(deadline_ns);
    if result == report_values::Result.Pending { return Compared.Pending; }
    let source .= comparing.sources[comparing.state.comparing];
    if result == report_values::Result.Different { source.changed = true; }
    else if !comparing.state.paired { source.missing--; }
    comparing.state.comparing = -1;
    Compared.Next
}

// Offsets refer to the unmodified array, including commas and whitespace.
// The old array can move when another server publishes. Only the cursor,
// never a borrowed slice, survives the end of a poll.
fn compare_previous(old: const u8[:], body: const u8[:], persistent: const u8[:],
                    deadline_ns: i64) -> Compared {
    while comparing.state.cursor < old.len {
        let start = comparing.state.cursor;
        let end = min(start + incoming::QUANTUM, old.len);
        let next = json::skip_space(old[..end], start);
        if next < end && old[next] == ',' { comparing.state.cursor = next + 1; continue; }
        comparing.state.cursor = next;
        if next < end { break; }
        if clock_ns() >= deadline_ns { return Compared.Pending; }
    }
    let at = comparing.state.cursor;
    if at == old.len || old[at] == ']' {
        comparing.state.cursor = old.len;
        return Compared.Reorder;
    }
    if comparing.state.paired && !comparing.state.reading {
        let offsets = incoming::packet.report_offsets[..];
        let i = comparing.state.ordinal;
        let a = offsets[i] as i64;
        let b = if i + 1 == offsets.len { body.len } else { offsets[i + 1] as i64 };
        if at + b - a <= old.len {
            while comparing.state.checked < b - a {
                let p = comparing.state.checked;
                let end = min(p + incoming::QUANTUM, b - a);
                if body[a + p..a + end] != old[at + p..at + end] { break; }
                comparing.state.checked = end;
                if end < b - a && clock_ns() >= deadline_ns { return Compared.Pending; }
            }
            if comparing.state.checked == b - a {
                let _ = track_source(incoming::node(comparing.state.next), persistent);
                comparing.state.cursor = at + b - a;
                comparing.state.checked = 0;
                return Compared.Next;
            }
        }
    }
    if !comparing.state.reading {
        comparing.state.base = incoming::begin_item(comparing.state.base, at, old.len);
        comparing.state.reading = true;
        comparing.state.checked = 0;
    }
    let result = incoming::decode(incoming::prior, old[comparing.state.base..], deadline_ns);
    if result == incoming::Result.Pending { return Compared.Pending; }
    if result != incoming::Result.Ready || incoming::prior_nodes.len == 0 {
        for &source in comparing.sources { source.changed = true; }
        comparing.state.cursor = old.len;
        return Compared.Reorder;
    }
    // A changed sort key switches to per-source queues. Keep this item
    // decoded until the remaining incoming items have been indexed.
    let compared = compare_item(incoming::prior_nodes[0], persistent, deadline_ns);
    if compared != Compared.Next { return compared; }
    comparing.state.cursor = comparing.state.base + incoming::prior.state.pos;
    comparing.state.reading = false;
    Compared.Next
}

fn compare_reports(d: Report, body: const u8[:], persistent: const u8[:], deadline_ns: i64) -> bool {
    if comparing.state.ticket != incoming::packet.state.ticket || comparing.state.generation != d.generation {
        comparing.state = Comparison { ticket: incoming::packet.state.ticket, generation: d.generation,
                                  next: incoming::first(incoming::packet.state.report), .. };
        comparing.links.clear();
        if comparing.items.count != 0 { comparing.items.clear(); }
        comparing.sources.clear();
        comparing.kept.clear();
        var offset = 0;
        while offset < persistent.len {
            let start = offset;
            let name = token_list::next(persistent, offset);
            comparing.sources.push(SourceCount { a: start, b: start + name.len, .. });
        }
    }
    if comparing.state.done { return true; }
    let old = report_body(d);
    var step = 0;
    var start = comparing.state.cursor;
    while comparing.state.next >= 0 {
        if comparing.state.paired {
            let status = compare_previous(old, body, persistent, deadline_ns);
            if status == Compared.Pending { return false; }
            if status == Compared.Reorder { comparing.state.paired = false; }
        }
        if !comparing.state.paired { add_source_item(comparing.state.next, persistent); }
        comparing.state.next = incoming::following(comparing.state.next);
        comparing.state.ordinal++;
        step++;
        if step == 32 || comparing.state.cursor - start >= incoming::QUANTUM {
            if clock_ns() >= deadline_ns { return false; }
            step = 0;
            start = comparing.state.cursor;
        }
    }
    comparing.state.paired = false;
    while comparing.state.cursor < old.len {
        if compare_previous(old, body, persistent, deadline_ns) == Compared.Pending { return false; }
        step++;
        if step == 32 || comparing.state.cursor - start >= incoming::QUANTUM {
            if clock_ns() >= deadline_ns { return false; }
            step = 0;
            start = comparing.state.cursor;
        }
    }
    for source in comparing.sources {
        if source.changed || source.missing != 0 { comparing.state.remap = true; continue; }
        if !source.present { continue; }
        token_list::add(comparing.kept, persistent[source.a..source.b]);
    }
    comparing.state.done = true;
    true
}
