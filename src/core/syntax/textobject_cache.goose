// Port of helix-core/src/syntax/textobject_cache.rs. A revision retains
// up to four capture indexes and 8 MiB of extents. Ties use query order.
namespace hx;
import std;
import core.syntax.layer_range;
import core.line_ending;
import core.selection;
import core.syntax.layers;
import core.syntax.predicates;
import core.syntax.transport;
import core.syntax.tree_sitter;

const OBJECT_CACHE_ENTRIES = 4;
const OBJECT_CACHE_RANGES = 8*1024*1024/32;
struct CaptureRange {
    start: i64,
    end: i64,
    order: i64,
    prefix: i64 = 0,
}
struct ObjectKey {
    layer: i64,
    ch: i64,
    mode: i64,
}
struct ObjectEntry {
    key: ObjectKey,
    first: i64,
    past: i64,
    touched: i64,
}

// An immutable syntax layer has one textobject query. Keep its extents
// together so changing from a movement to a selection, or asking about
// a different object, does not traverse the same tree again. The four
// position indexes still take precedence in the shared 8 MiB budget.
struct ObjectExtent { start: i64 = 0, end: i64 = 0 }
struct ObjectCapture {
    ch: i64, rank: i64,
    first: i64 = 0, past: i64 = 0,
    group: i64 = -1,
}
root struct ObjectQuery {
    layer: i64 = -1,
    captures: ObjectCapture[>..] = [],
    extents: ObjectExtent[>..] = [],
}
var object_query = ObjectQuery {};

fn clear_object_query(q: ObjectQuery&) {
    q.layer = -1;
    q.captures.clear();
    q.extents.clear();
}

fn fit_object_query(q: ObjectQuery&, indexed: i64) {
    // Each extent stores two byte positions, half the size of an
    // indexed range with capture order and prefix maximum.
    if q.extents.len > 2*(OBJECT_CACHE_RANGES-indexed) { clear_object_query(q); }
}

var object_revision = -1;
var object_epoch = -1;
var object_size = 0;
var object_clock = 0;
var object_serial = 0;
var object_generation = -1;
var object_language: i64 = -1;
var object_layers: ts::Layer[>..] = [];
var object_spans: ts::Span[>..] = [];
var object_entries: ObjectEntry[>..] = [];
var object_ranges: CaptureRange[>..] = [];

fn index_capture_ranges(hits: const Range[:], reverse: bool, out: CaptureRange[>..]&) {
    for h,i in hits { out.push(CaptureRange { start:lo(h),end:hi(h),order:i, .. }); }
    if reverse {
        sort(out) { a,b => a.end < b.end || (a.end == b.end && a.start > b.start) };
        return;
    }
    sort(out) { a,b => a.start < b.start || (a.start == b.start && a.order < b.order) };
    var end = 0;
    for &item in out {
        end = max(end,item.end);
        item.prefix = end;
    }
}

fn capture_for_pos(ranges: const CaptureRange[:], pos: i64, mode: i64) -> Range {
    var a = 0;
    var b = ranges.len;
    while a < b {
        let mid = a + (b-a)/2;
        let before = if mode == -2 { ranges[mid].end < pos } else { ranges[mid].start <= pos };
        if before { a = mid+1; } else { b = mid; }
    }
    if mode == -2 {
        if a == 0 { return point(-1); }
        return range(ranges[a-1].start,ranges[a-1].end);
    }
    if mode == -1 {
        if a == ranges.len { return point(-1); }
        let start = ranges[a].start;
        var end = ranges[a].end;
        while a < ranges.len && ranges[a].start == start {
            end = max(end,ranges[a].end);
            a += 1;
        }
        return range(start,end);
    }
    var best = -1;
    while a > 0 {
        a -= 1;
        let h = ranges[a];
        if h.prefix <= pos { break; }
        if h.end <= pos { continue; }
        if best < 0 { best = a; continue; }
        let old = ranges[best];
        let len = h.end-h.start;
        if len < old.end-old.start || (len == old.end-old.start && h.order < old.order) { best = a; }
    }
    if best < 0 { return point(-1); }
    return range(ranges[best].start,ranges[best].end);
}

fn prepare_object_cache(text: const u8[:], revision: i64) {
    if revision >= 0 && object_revision == revision && object_size == text.len &&
       object_epoch == line_epoch && object_language == ts::active &&
       object_generation == ts::generation { return; }
    clear_object_query(object_query);
    object_entries.clear();
    object_ranges.clear();
    object_layers.clear();
    object_spans.clear();
    object_clock = 0;
    object_serial += 1;
    object_generation = ts::generation;
    object_revision = revision;
    object_epoch = line_epoch;
    object_size = text.len;
    object_language = ts::active;
    if ts::active >= 0 {
        let _ = ts::layers(ts::active,text,0,text.len,revision,object_layers,object_spans,true);
    }
}

fn in_object_span(layer: ts::Layer, pos: i64) -> bool {
    layer_contains(layer,object_spans,pos)
}

fn layer_for_object_range(start: i64, end: i64) -> i64 {
    layer_for_range(object_layers,object_spans,start,end)
}

fn layer_at_object(pos: i64) -> i64 { layer_for_object_range(pos,pos) }

fn cached_object(key: ObjectKey, pos: i64) -> Range, bool {
    for &entry in object_entries {
        if entry.key == key {
            object_clock += 1;
            entry.touched = object_clock;
            return capture_for_pos(object_ranges[entry.first..entry.past],pos,key.mode),true;
        }
    }
    return point(-1),false;
}

fn evict_object() {
    var idx = 0;
    for entry,i in object_entries {
        if entry.touched < object_entries[idx].touched { idx = i; }
    }
    let item = object_entries[idx];
    let len = item.past-item.first;
    object_ranges[item.first..object_ranges.len-len].move_from(object_ranges[item.past..]);
    object_ranges.pop_n(len);
    object_entries[idx..object_entries.len-1].move_from(object_entries[idx+1..]);
    object_entries.pop_n(1);
    for &entry in object_entries {
        if entry.first >= item.past { entry.first -= len; entry.past -= len; }
    }
}

fn record_object(key: ObjectKey, hits: const Range[:], pos: i64) -> Range {
    var sorted: CaptureRange[>..] = [];
    index_capture_ranges(hits,key.mode == -2,sorted);
    let result = capture_for_pos(sorted,pos,key.mode);
    if sorted.len <= OBJECT_CACHE_RANGES {
        while object_entries.len >= OBJECT_CACHE_ENTRIES || object_ranges.len+sorted.len > OBJECT_CACHE_RANGES {
            evict_object();
        }
        object_clock += 1;
        object_entries.push(ObjectEntry { key:key,first:object_ranges.len,
                            past:object_ranges.len+sorted.len,touched:object_clock });
        object_ranges.append(sorted);
        fit_object_query(object_query,object_ranges.len);
    }
    return result;
}

fn object_name(ch: i64) -> const u8[:] {
    if ch == 'f' { return "function"; }
    if ch == 't' { return "class"; }
    if ch == 'a' { return "parameter"; }
    if ch == 'T' { return "test"; }
    if ch == 'c' { return "comment"; }
    if ch == 'x' { return "xml-element"; }
    if ch == 'e' { return "entry"; }
    return "";
}

fn capture_rank(suffix: const u8[:]) -> i64 {
    if suffix == "movement" { return 2; }
    if suffix == "around" { return 1; }
    if suffix == "inside" { return 0; }
    -1
}

fn load_object_query(q: ObjectQuery&, layer: i64, base: i64, names: const u8[:][:],
                     raw: const ts::RawCapture[:], groups: const ts::Group[:]) {
    clear_object_query(q);
    q.layer = layer;
    var ids: i64[>..] = [];
    for value in names {
        let name,suffix,ok = split_once(value,'.');
        let rank = if ok { capture_rank(suffix) } else { -1 };
        var id = -1;
        if rank >= 0 {
            for ch in "ftacTex" {
                if object_name(ch) != name { continue; }
                id = q.captures.len;
                q.captures.push(ObjectCapture { ch: ch, rank: rank, .. });
                break;
            }
        }
        ids.push(id);
    }
    // A match may capture the same name more than once, interleaved
    // with other captures. Count each name once per retained match.
    for g,i in groups {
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
    q.extents.resize(count,ObjectExtent {});
    for g,i in groups {
        if !g.keep { continue; }
        for c in raw[g.first..g.past] {
            let id = ids[c.id];
            if id < 0 { continue; }
            let entry .= q.captures[id];
            if entry.group != i {
                entry.group = i;
                q.extents[entry.past].start = base+c.start;
                entry.past += 1;
            }
            q.extents[entry.past-1].end = base+c.end;
        }
    }
}

// Movement uses the first capture *declared* in the grammar, even when
// the current document happens to contain no matches of that type.
fn select_objects(q: const ObjectQuery&, key: ObjectKey, hits: Range[>..]&) {
    var selected = -1;
    for entry,i in q.captures {
        if entry.ch != key.ch || (key.mode >= 0 && entry.rank != key.mode) { continue; }
        if selected < 0 || entry.rank > q.captures[selected].rank { selected = i; }
    }
    if selected < 0 { return; }
    let entry = q.captures[selected];
    for h in q.extents[entry.first..entry.past] { hits.push(range(h.start,h.end)); }
}

fn layer_objects(text: const u8[:], key: ObjectKey, hits: Range[>..]&) -> bool {
    if key.layer < 0 { return false; }
    if object_query.layer == key.layer {
        select_objects(object_query,key,hits);
        return true;
    }
    let layer = object_layers[key.layer];
    let source = text[layer.start..layer.end];
    if !ts::request_ranges(layer.language,source,"textobjects",0,source.len,
                           if layer.parent < 0 { object_revision } else { -1 },
                           ts::layer_ranges(layer,object_spans),layer.start,layer.id,-1,layer.parent >= 0,layer.origin) { return false; }
    var names: const u8[:][>..] = [];
    var patterns: ts::Pattern[>..] = [];
    var raw: ts::RawCapture[>..] = [];
    var groups: ts::Group[>..] = [];
    var order: i64[>..] = [];
    if !ts::matches(source,names,patterns,raw,groups,order,false,layer.start,-1) { return false; }
    load_object_query(object_query,key.layer,layer.start,names,raw,groups);
    select_objects(object_query,key,hits);
    fit_object_query(object_query,object_ranges.len);
    return true;
}
