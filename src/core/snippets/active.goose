// helix-core/src/snippets/active.rs
namespace snippet;

import core.snippets.render;
import core.diff;
import core.transaction;
import dictionary;

root struct Active {
    spans: hx::Range[>..] = [],
    stops: Stop[>..] = [],
    choices: u8[>..] = [],
    current: i64 = -1,
    moved: bool = false,
}

fn clear(active: Active&) {
    active.spans.clear();
    active.stops.clear();
    active.choices.clear();
    active.current = -1;
    active.moved = false;
}

fn insert(active: Active&, rendered: const Rendered&, at: i64) {
    active.spans.push(hx::range(at, at + rendered.text.len));
    for stop in rendered.stops {
        var s = stop;
        s.start += at;
        s.end += at;
        s.choice_start += active.choices.len;
        s.choice_end += active.choices.len;
        active.stops.push(s);
    }
    // A discarded duplicate definition may be the only occurrence of
    // the final tabstop. Keep navigation out of that inactive placeholder.
    if rendered.stops.len == 0 || rendered.stops[rendered.stops.len - 1].id != 0 {
        let end = at + rendered.text.len;
        active.stops.push(Stop { id: 0, start: end, end: end, .. });
    }
    active.choices.append(rendered.choices);
}

fn activate(active: Active&) {
    sort(active.stops) { a, b => earlier(a, b) };
    active.current = if active.stops.len > 0 { 0 } else { -1 };
    active.moved = false;
}

fn running(active: const Active&) -> bool {
    active.current >= 0 && active.current < active.stops.len && active.stops[active.current].id != 0
}

fn valid(active: const Active&, pos: i64) -> bool {
    for span in active.spans { if span.anchor <= pos && pos <= span.head { return true; } }
    false
}

// Helix hands the stops to a highlighter that reads ranges in text order. A
// stop that starts before an earlier stop therefore only counts from the point
// that the highlighter has reached, and it cuts that earlier stop short.
fn highlighted(active: const Active&, out: hx::Range[>..]&) {
    var at = 0;
    var end = -1;
    for stop in active.stops {
        if end >= 0 && end <= max(stop.start, at) {
            if end > at { out.push(hx::range(at, end)); at = end; }
        } else if end >= 0 && stop.start > at { out.push(hx::range(at, stop.start)); }
        at = max(at, stop.start);
        end = stop.end;
    }
    if end > at { out.push(hx::range(at, end)); }
}

// The editor keeps ranges sorted and disjoint. A selection crossing a
// snippet boundary ends the session even if another cursor stays inside.
fn valid_selection(active: const Active&, ranges: const hx::Range[:]) -> bool {
    var i = 0;
    for r in ranges {
        let start = hx::lo(r);
        while i < active.spans.len && active.spans[i].head <= start { i++; }
        if i >= active.spans.len || active.spans[i].anchor > start ||
           active.spans[i].head < hx::hi(r) { return false; }
    }
    true
}

fn selections(active: const Active&, ranges: hx::Range[>..]&, forward: bool = true) {
    if active.current < 0 || active.current >= active.stops.len { return; }
    let id = active.stops[active.current].id;
    for i in active.current..active.stops.len {
        let s = active.stops[i];
        if s.id != id { break; }
        ranges.push(if forward { hx::range(s.start, s.end) } else { hx::range(s.end, s.start) });
    }
}

// A boundary can be both the end of one insertion and the start of
// the next. At insertion time the mapped cursor index is unambiguous.
fn initial_primary(active: const Active&, index: i64) -> i64 {
    if active.current < 0 || active.current >= active.stops.len || active.spans.len == 0 { return 0; }
    var n = active.current;
    let id = active.stops[n].id;
    while n < active.stops.len && active.stops[n].id == id { n++; }
    clamp(index, 0, active.spans.len - 1) * ((n - active.current) / active.spans.len)
}

// Preserve the primary insertion when placeholders have multiple mirrors.
fn primary(active: const Active&, pos: i64) -> i64 {
    if active.current < 0 || active.current >= active.stops.len { return 0; }
    for span in active.spans {
        if pos < span.anchor || pos > span.head { continue; }
        let id = active.stops[active.current].id;
        for i in active.current..active.stops.len {
            let item = active.stops[i];
            if item.id != id { break; }
            if item.start >= span.anchor && item.end <= span.head { return i - active.current; }
        }
        break;
    }
    0
}

// helix_stdx::range::is_exact_subset. An empty span after the text of its
// parent is outside, unless the next insertion starts at the same place.
fn nested_in(outer: const Active&, inner: const Active&) -> bool {
    if !running(outer) || outer.spans.len == 0 || inner.spans.len % outer.spans.len != 0 { return false; }
    var i = 0;
    var matched = true;
    for span in inner.spans {
        while i < outer.spans.len && outer.spans[i].head <= span.anchor && outer.spans[i].anchor < span.anchor {
            if !matched { return false; }
            matched = false;
            i++;
        }
        if i == outer.spans.len || span.anchor < outer.spans[i].anchor || span.head > outer.spans[i].head { return false; }
        matched = true;
    }
    i+1 == outer.spans.len
}

// Splice a completed snippet into the current tabstop while keeping earlier
// and later placeholders live. The embedded $0 becomes a regular tabstop.
fn insert_subsnippet(outer: Active&, inner: const Active&) {
    if !nested_in(outer, inner) {
        clear(outer);
        outer.spans.append(inner.spans);
        outer.stops.append(inner.stops);
        outer.choices.append(inner.choices);
        outer.current = inner.current;
        return;
    }
    let current = outer.stops[outer.current];
    var old_ids = dictionary<i64, i64> {};
    var new_ids = dictionary<i64, i64> {};
    let _ = old_ids.get_or_insert(0, 0);
    var next = 1;
    for stop in outer.stops {
        if stop.id == current.id {
            if new_ids.count == 0 {
                for child in inner.stops {
                    if new_ids.get_or_insert(child.id, next) == next { next++; }
                }
            }
        } else if old_ids.get_or_insert(stop.id, next) == next { next++; }
    }
    let parent = old_ids.get_or_insert(current.parent, -1);
    let _ = old_ids.get_or_insert(current.id, parent);
    var updated: Stop[>..] = [];
    for stop in outer.stops {
        if stop.id == current.id { continue; }
        var s = stop;
        s.id = old_ids.get_or_insert(stop.id, -1);
        s.parent = old_ids.get_or_insert(stop.parent, -1);
        updated.push(s);
    }
    for stop in inner.stops {
        var s = stop;
        s.id = new_ids.get_or_insert(stop.id, -1);
        s.parent = new_ids.get_or_insert(stop.parent, parent);
        s.choice_start += outer.choices.len;
        s.choice_end += outer.choices.len;
        updated.push(s);
    }
    sort(updated) { a, b => earlier(a, b) };
    outer.stops.clear();
    outer.stops.append(updated);
    outer.choices.append(inner.choices);
    outer.moved = true;
}

fn advance(active: Active&, forward: bool) -> bool {
    if !running(active) { return false; }
    var p = active.current;
    let id = active.stops[p].id;
    if forward {
        while p < active.stops.len && active.stops[p].id == id { p++; }
        if p >= active.stops.len { return false; }
    } else {
        if p == 0 { return false; }
        p--;
        while p > 0 && active.stops[p].id == active.stops[p - 1].id { p--; }
    }
    active.current = p;
    active.moved = true;
    true
}

// LENGTH is the size of the text before the changes.
fn map_changes(active: Active&, length: i64, changes: const diff::Change[:], data: const u8[:]) {
    if !running(active) || changes.len == 0 { return; }
    var t = hx::Transaction {};
    for h in changes { hx::change(t, h.start, h.end, data[h.a..h.b]); }
    if !hx::prepare(t, length) { clear(active); return; }
    // A replacement keeps its leading boundary in place. A pure insertion
    // moves the same boundary past the inserted text. Map each sorted run
    // in one walk so mirrored placeholders scale with the number of cursors.
    var mapping = hx::Mapping {};
    var empty = true;
    for &span in active.spans {
        span.anchor = hx::map_endpoint("", t, mapping, span.anchor, hx::Assoc.After);
        span.head = hx::map_endpoint("", t, mapping, span.head, hx::Assoc.After);
        if span.head > span.anchor { empty = false; }
    }
    if empty { clear(active); return; }
    // Placeholders containing the active placeholder grow with it.
    var parents = dictionary<i64, i64> {};
    for stop in active.stops { let _ = parents.get_or_insert(stop.id, stop.parent); }
    var ancestors = dictionary<i64, bool> {};
    // The initial selection is installed before any tabstop is activated.
    var id = if active.moved { active.stops[active.current].id } else { -1 };
    while id >= 0 && ancestors.get(id) == null {
        let _ = ancestors.get_or_insert(id, true);
        id = parents.get_or_insert(id, -1);
    }
    var previous = -1;
    var end = 0;
    for &s in active.stops {
        if s.id != previous { previous = s.id; end = 0; mapping = hx::Mapping {}; }
        let assoc = if ancestors.get(s.id) != null || s.start == s.end { hx::Assoc.After } else { hx::Assoc.Before };
        s.start = max(end, hx::map_endpoint("", t, mapping, s.start, hx::Assoc.After));
        s.end = max(s.start, hx::map_endpoint("", t, mapping, s.end, assoc));
        end = s.end;
    }
}
