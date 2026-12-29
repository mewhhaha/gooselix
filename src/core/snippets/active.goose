// helix-core/src/snippets/active.rs
namespace snippet;

import core.snippets.render;
import core.diff;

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
    let current = active.stops[active.current].id;
    for &s in active.stops {
        let after = s.id == current || s.start == s.end;
        s.start = mapped(s.start, changes, true);
        s.end = max(s.start, mapped(s.end, changes, after));
    }
}
