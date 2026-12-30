// helix-core/src/snippets/active.rs
namespace snippet;

import core.snippets.render;
import core.diff;
import dictionary;

root struct Active {
    spans: hx::Range[>..] = [],
    stops: Stop[>..] = [],
    choices: u8[>..] = [],
    current: i64 = -1,
}

fn clear(active: Active&) {
    active.spans.clear();
    active.stops.clear();
    active.choices.clear();
    active.current = -1;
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
}

fn running(active: const Active&) -> bool {
    active.current >= 0 && active.current < active.stops.len && active.stops[active.current].id != 0
}

fn valid(active: const Active&, pos: i64) -> bool {
    for span in active.spans { if span.anchor <= pos && pos <= span.head { return true; } }
    false
}

fn selections(active: const Active&, ranges: hx::Range[>..]&) {
    if active.current < 0 || active.current >= active.stops.len { return; }
    let id = active.stops[active.current].id;
    for i in active.current..active.stops.len {
        let s = active.stops[i];
        if s.id != id { break; }
        ranges.push(hx::range(s.start, s.end));
    }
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

fn nested_in(outer: const Active&, inner: const Active&) -> bool {
    if !running(outer) || outer.spans.len == 0 || inner.spans.len == 0 || inner.spans.len % outer.spans.len != 0 { return false; }
    let per_cursor = inner.spans.len / outer.spans.len;
    for span, i in inner.spans {
        let parent = outer.spans[i / per_cursor];
        if span.anchor < parent.anchor || span.head > parent.head { return false; }
    }
    true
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
    var old_ids = dictionary<i64,i64> {};
    var new_ids = dictionary<i64,i64> {};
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
    true
}

fn mapped(pos: i64, changes: const diff::Change[:], after: bool) -> i64 {
    var delta = 0;
    for h in changes {
        if pos < h.start { break; }
        if pos < h.end || (pos == h.start && h.start == h.end) {
            return h.start + delta + (if after { h.b - h.a } else { 0 });
        }
        delta += (h.b - h.a) - (h.end - h.start);
    }
    pos + delta
}

fn map_changes(active: Active&, changes: const diff::Change[:]) {
    if !running(active) { return; }
    var empty = true;
    for &span in active.spans {
        span.anchor = mapped(span.anchor, changes, true);
        span.head = mapped(span.head, changes, true);
        if span.head > span.anchor { empty = false; }
    }
    if empty { clear(active); return; }
    // Placeholders containing the active placeholder grow with it.
    var parents = dictionary<i64,i64> {};
    for stop in active.stops { let _ = parents.get_or_insert(stop.id, stop.parent); }
    var ancestors = dictionary<i64,bool> {};
    var id = active.stops[active.current].id;
    while id >= 0 && ancestors.get(id) == null {
        let _ = ancestors.get_or_insert(id, true);
        id = parents.get_or_insert(id, -1);
    }
    for &s in active.stops {
        let after = ancestors.get(s.id) != null || s.start == s.end;
        s.start = mapped(s.start, changes, true);
        s.end = max(s.start, mapped(s.end, changes, after));
    }
}
