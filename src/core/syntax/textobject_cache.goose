// The text objects of the document that commands work on. The parser answers
// for a part of a syntax layer at a time, so that a command in a large document
// costs what is near the cursor. Cached parts hold up to 8 MiB.
namespace hx;

import std;
import core.selection;
import core.syntax.layer_map;
import core.syntax.layers;
import core.syntax.predicates;
import core.syntax.query;
import core.syntax.query_result;
import core.syntax.transport;

// The first part that is searched around a cursor. Each further one doubles.
const OBJECT_WINDOW = 16384;
const MAX_OBJECT_RANGES = 262144;
const OBJECT_INDEXES = 64;

// Inside and around the position, or the closest after and before it.
enum Pick { Inside, Around, Next, Previous }

struct Window { layer: i64, first: i64, past: i64 }

// All ranges of one capture name in a window. `rank` is the last part of the
// name: movements prefer .movement, then .around, then .inside.
struct ObjectCapture { ch: i64, rank: i64, first: i64 = 0, past: i64 = 0, group: i64 = -1 }

// What the parser returned last, for all objects.
root struct ObjectQuery {
    window: Window = Window { layer: -1, first: 0, past: 0 },
    captures: ObjectCapture[>..] = [],
    extents: Range[>..] = [],
}

// The ranges of one object in a window, sorted for one kind of lookup.
struct ObjectIndex { window: Window, ch: i64, pick: Pick, first: i64 = 0, past: i64 = 0, used: i64 = 0 }
// Order is the place in the query results, which decides between ranges of the
// same length. Reach is the largest end up to here.
struct CaptureRange { start: i64, end: i64, order: i64, reach: i64 = 0 }

root struct ObjectCache {
    serial: i64 = -1,       // of the layer map
    clock: i64 = 0,
    indexes: ObjectIndex[>..] = [],
    ranges: CaptureRange[>..] = [],
}
var object_query = ObjectQuery {};
var object_cache = ObjectCache {};

fn index_ranges(hits: const Range[:], pick: Pick, out: CaptureRange[>..]&) {
    for h, i in hits { out.push(CaptureRange { start: lo(h), end: hi(h), order: i, .. }); }
    if pick == Pick.Previous {
        sort(out) { a, b => a.end < b.end || (a.end == b.end && a.start > b.start) };
        return;
    }
    sort(out) { a, b => a.start < b.start || (a.start == b.start && a.order < b.order) };
    var reach = 0;
    for &item in out {
        reach = max(reach, item.end);
        item.reach = reach;
    }
}

// The number of ranges for which the condition holds. They are in front.
fn partition<F>(ranges: const CaptureRange[:]) -> i64 {
    var a = 0;
    var b = ranges.len;
    while a < b {
        let mid = a+(b-a)/2;
        if F(ranges[mid]) { a = mid+1; } else { b = mid; }
    }
    a
}

fn pick_range(ranges: const CaptureRange[:], pos: i64, pick: Pick) -> Range, bool {
    match pick {
        Previous => {
            let n = partition(ranges) { it.end < pos };
            if n == 0 { return point(0), false; }
            return range(ranges[n-1].start, ranges[n-1].end), true;
        },
        Next => {
            var i = partition(ranges) { it.start <= pos };
            if i == ranges.len { return point(0), false; }
            let start = ranges[i].start;
            var end = ranges[i].end;
            while i < ranges.len && ranges[i].start == start { end = max(end, ranges[i].end); i += 1; }
            return range(start, end), true;
        },
        _ => {
            var best = -1;
            var i = partition(ranges) { it.start <= pos };
            while i > 0 && ranges[i-1].reach > pos {
                i -= 1;
                let h = ranges[i];
                if h.end <= pos { continue; }
                if best < 0 { best = i; continue; }
                let old = ranges[best];
                let len = h.end-h.start;
                if len < old.end-old.start || (len == old.end-old.start && h.order < old.order) { best = i; }
            }
            if best < 0 { return point(0), false; }
            return range(ranges[best].start, ranges[best].end), true;
        },
    }
}

// A known injection can own this position without having a query for text
// objects. The language around it must not supply one.
fn object_at(text: const u8[:], pos: i64, ch: i64, pick: Pick) -> Range, bool {
    let id = layer_at(text, pos, pos);
    if id < 0 { return point(0), false; }
    let layer = layer_map.layers[id];
    var at = if pick == Pick.Previous { pos-1 } else { pos };
    var size = OBJECT_WINDOW;
    loop {
        at = max(layer.start, min(at, layer.end-1));
        let index = object_index(text, id, at, size, ch, pick);
        let w = index.window;
        let range, found = pick_range(object_cache.ranges[index.first..index.past], pos, pick);
        // What begins after a window or ends before it can be farther away
        // than another range that is not known yet.
        match pick {
            Next => {
                if w.past == layer.end || (found && range.anchor < w.past) { return range, found; }
                at = w.past;
            },
            Previous => {
                if w.first == layer.start || (found && range.head > w.first) { return range, found; }
                at = w.first-1;
            },
            _ => { return range, found; },
        }
        size *= 2;
    }
}

fn object_index(text: const u8[:], id: i64, at: i64, size: i64, ch: i64, pick: Pick) -> ObjectIndex {
    let c .= object_cache;
    if c.serial != layer_map.serial { clear_objects(); }
    c.clock += 1;
    for &entry in c.indexes {
        if entry.ch == ch && entry.pick == pick && in_window(entry.window, id, at) { entry.used = c.clock; return entry; }
    }
    if !in_window(object_query.window, id, at) { query_objects(text, id, at, size); }
    var hits: Range[>..] = [];
    select_objects(ch, pick, hits);
    var sorted: CaptureRange[>..] = [];
    index_ranges(hits, pick, sorted);
    keep_index(ObjectIndex { window: object_query.window, ch: ch, pick: pick, .. }, sorted)
}

fn keep_index(index: ObjectIndex, sorted: const CaptureRange[:]) -> ObjectIndex {
    let c .= object_cache;
    while c.indexes.len > 0 && (c.indexes.len >= OBJECT_INDEXES || c.ranges.len+sorted.len > MAX_OBJECT_RANGES) {
        evict_object();
    }
    var entry = index;
    entry.first = c.ranges.len;
    entry.past = c.ranges.len+sorted.len;
    entry.used = c.clock;
    c.indexes.push(entry);
    c.ranges.append(sorted);
    if object_query.extents.len > MAX_OBJECT_RANGES { forget_query(); }
    entry
}

fn in_window(w: Window, layer: i64, at: i64) -> bool { w.layer == layer && w.first <= at && at < w.past }

fn clear_objects() {
    object_cache.serial = layer_map.serial;
    object_cache.indexes.clear();
    object_cache.ranges.clear();
    forget_query();
}

fn forget_query() {
    object_query.window.layer = -1;
    object_query.captures.clear();
    object_query.extents.clear();
}

// Drop the index that was not used for the longest time.
fn evict_object() {
    let c .= object_cache;
    var oldest = 0;
    for entry, i in c.indexes { if entry.used < c.indexes[oldest].used { oldest = i; } }
    let old = c.indexes[oldest];
    let len = old.past-old.first;
    c.ranges[old.first..c.ranges.len-len].move_from(c.ranges[old.past..]);
    c.ranges.pop_n(len);
    c.indexes[oldest..c.indexes.len-1].move_from(c.indexes[oldest+1..]);
    c.indexes.pop_n(1);
    for &entry in c.indexes { if entry.first >= old.past { entry.first -= len; entry.past -= len; } }
}

fn object_name(ch: i64) -> const u8[:] {
    match ch {
        'f' => "function",
        't' => "class",
        'a' => "parameter",
        'T' => "test",
        'c' => "comment",
        'x' => "xml-element",
        'e' => "entry",
        _ => "",
    }
}

fn capture_rank(suffix: const u8[:]) -> i64, bool {
    if suffix == "movement" { return 2, true; }
    if suffix == "around" { return 1, true; }
    if suffix == "inside" { return 0, true; }
    return 0, false;
}

// Ask the parser for all objects that touch a part of a layer.
fn query_objects(text: const u8[:], id: i64, at: i64, size: i64) {
    let layer = layer_map.layers[id];
    let first = layer.start+(at-layer.start)/size*size;
    forget_query();
    object_query.window = Window { layer: id, first: first, past: min(layer.end, first+size) };
    let source = ts::layer_source(layer, layer_map.spans, text, layer_map.revision);
    let ask = ts::Ask.Captures { kind: ts::Kind.Textobjects, first: first-layer.start,
                                 past: object_query.window.past-layer.start };
    var names: const u8[:][>..] = [];
    var patterns: ts::Pattern[>..] = [];
    var raw: ts::RawCapture[>..] = [];
    var groups: ts::Group[>..] = [];
    var order: i64[>..] = [];
    if !ts::request(source, ask) ||
       !ts::matches(source.text, names, patterns, raw, groups, order, ts::Kind.Textobjects, layer.start) {
        // The language has no objects.
        object_query.window = Window { layer: id, first: layer.start, past: layer.end };
        return;
    }
    load_objects(names, layer.start, raw, groups);
}

fn load_objects(names: const u8[:][:], base: i64, raw: const ts::RawCapture[:], groups: const ts::Group[:]) {
    let q .= object_query;
    var ids: i64[>..] = [];
    for value in names {
        ids.push(-1);
        let name, suffix, _ = split_once(value, '.');
        let rank, known = capture_rank(suffix);
        guard known else { continue; }
        for ch in "ftacTex" {
            if object_name(ch) == name {
                ids[ids.len-1] = q.captures.len;
                q.captures.push(ObjectCapture { ch: ch, rank: rank, .. });
            }
        }
    }
    // A match may capture the same name more than once, interleaved
    // with other captures. Count each name once per retained match.
    for g, i in groups {
        if !g.keep { continue; }
        for c in raw[g.first..g.past] {
            let id = ids[c.id];
            if id < 0 || q.captures[id].group == i { continue; }
            q.captures[id].group = i;
            q.captures[id].past += 1;
        }
    }
    var count = 0;
    for &entry in q.captures {
        let size = entry.past;
        entry.first = count;
        entry.past = count;
        entry.group = -1;
        count += size;
    }
    q.extents.resize(count, point(0));
    for g, i in groups {
        if !g.keep { continue; }
        for c in raw[g.first..g.past] {
            let id = ids[c.id];
            if id < 0 { continue; }
            let entry .= q.captures[id];
            if entry.group != i {
                entry.group = i;
                q.extents[entry.past].anchor = base+c.start;
                entry.past += 1;
            }
            q.extents[entry.past-1].head = base+c.end;
        }
    }
}

// Movement uses the first capture *declared* in the grammar, even when
// the current document happens to contain no matches of that type.
fn select_objects(ch: i64, pick: Pick, hits: Range[>..]&) {
    let wanted = match pick { Inside => 0, Around => 1, _ => -1 };
    var selected = -1;
    for entry, i in object_query.captures {
        if entry.ch != ch || (wanted >= 0 && entry.rank != wanted) { continue; }
        if selected < 0 || entry.rank > object_query.captures[selected].rank { selected = i; }
    }
    if selected < 0 { return; }
    let entry = object_query.captures[selected];
    hits.append(object_query.extents[entry.first..entry.past]);
}
