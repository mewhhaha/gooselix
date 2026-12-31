// tree-house/src/{query_iter,highlighter}.rs. Syntax inspection reports
// every active theme scope, including the ones underneath the top style.
// Keep captures in query order until their injection and theme are known.
namespace ts;
import std;
import core.syntax;
import core.syntax.layers;
import core.syntax.highlighter;
import core.syntax.query_result;
import core.syntax.transport;
import platform.linux;

struct InjectionPart {
    sequence: i64,
    start: i64,
    end: i64,
    layer: i64,
}

struct HighlightLayer {
    parent: i64,
    end: i64,
    at: i64,
    past: i64,
    child: i64,
    child_end: i64,
    inherited: i64 = 0,
    dormant: i64 = -1,
}

enum HighlightKind { Capture, Enter, Exit, Done }
struct HighlightEvent {
    kind: HighlightKind,
    at: i64,
    index: i64,
    finished: bool = false,
}

root struct HighlightQuery {
    current: i64 = 0,
    layers: HighlightLayer[>..] = [],
    parts: InjectionPart[>..] = [],
    marks: Mark[>..] = [],
    scopes: i64[>..] = [],
    next: i64[>..] = [],
    active: i64[>..] = [],
}

fn event_before(a: const Mark&, b: const Mark&) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    let local_a = a.pattern == LOCAL_REFERENCE;
    let local_b = b.pattern == LOCAL_REFERENCE;
    if local_a != local_b { return local_b; }
    a.index < b.index
}

// Append the ranges of all injections directly inside layer i. Child layers
// are grouped by parent. A combined layer may appear several times among the
// ranges of other children.
fn injection_parts(q: HighlightQuery&, stack: const Layer[:], spans: const Span[:],
                   i: i64, first: i64, next: i64&) -> bool {
    let item = [InjectionPart { .. }];
    let capacity = unix::document_limit()/bytes_of(item).len;
    let start = q.parts.len;
    while next < stack.len && stack[next].parent == i {
        let child = stack[next];
        for s in spans[child.first..child.past] {
            if s.end < first { continue; }
            if q.parts.len >= capacity { return false; }
            q.parts.push(InjectionPart { start: s.start, end: s.end, layer: next, sequence: s.sequence });
        }
        next += 1;
    }
    sort(q.parts[start..]) { a,b =>
        a.sequence < b.sequence || (a.sequence == b.sequence && a.start < b.start)
    };
    true
}

fn highlight_query(q: HighlightQuery&, language: const u8[:], text: const u8[:],
                   first: i64, past: i64, revision: i64, dump: bool = false) -> bool {
    var stack: Layer[>..] = [];
    var spans: Span[>..] = [];
    if !layers(language,text,first,past,revision,stack,spans,true) { return false; }
    var next = 1;
    var parsed = false;
    var marks: Mark[>..] = [];
    for layer,i in stack {
        let start = q.parts.len;
        if !injection_parts(q,stack,spans,i,first,next) { return false; }
        let begin = q.marks.len;
        marks.clear();
        if raw_marks(layer,spans,text,first,past,revision,marks,dump) {
            parsed = true;
            if marks.len > mark_limit()-begin { return false; }
            sort(marks) { a,b => event_before(a,b) };
            q.marks.append(marks);
        }
        q.layers.push(HighlightLayer {
            parent: layer.parent, end: layer.end, at: begin, past: q.marks.len,
            child: start, child_end: q.parts.len, ..
        });
    }
    q.next.resize(q.marks.len,-1);
    q.layers.len > 0 && (parsed || last_error.len == 0)
}

// Resume the same query iterator when a combined injection reappears.
// Host captures wholly inside an injection are consumed by its child.
// Captures starting at the boundary are emitted by the host first.
fn next_highlight(q: HighlightQuery&) -> HighlightEvent {
    while true {
        let id = q.current;
        let layer .= q.layers[id];
        let child = layer.child < layer.child_end && q.parts[layer.child].start <= layer.end;
        if layer.at < layer.past && q.marks[layer.at].start <= layer.end {
            let index = layer.at;
            let m .= q.marks[index];
            if !child || m.start < q.parts[layer.child].end {
                layer.at += 1;
                if child && m.start > q.parts[layer.child].start &&
                   m.end <= q.parts[layer.child].end { continue; }
                return HighlightEvent { at: m.start, kind: HighlightKind.Capture, index: index, .. };
            }
        }
        if child {
            let part = q.parts[layer.child];
            layer.child += 1;
            q.current = part.layer;
            q.layers[part.layer].end = part.end;
            return HighlightEvent { at: part.start, kind: HighlightKind.Enter, index: part.layer, .. };
        }
        if layer.parent < 0 { return HighlightEvent { at: 1<<62, kind: HighlightKind.Done, .. }; }
        q.current = layer.parent;
        return HighlightEvent {
            at: layer.end, kind: HighlightKind.Exit, index: id,
            finished: layer.at == layer.past && layer.child == layer.child_end
        };
    }
}

fn end_highlights(q: HighlightQuery&, at: i64) {
    while q.active.len > 0 && q.marks[q.active[q.active.len-1]].end == at {
        let _ = q.active.pop();
    }
}

fn enter_highlights(q: HighlightQuery&, id: i64) {
    let layer .= q.layers[id];
    layer.inherited = q.active.len;
    while layer.dormant >= 0 {
        q.active.push(layer.dormant);
        layer.dormant = q.next[layer.dormant];
    }
}

fn exit_highlights(q: HighlightQuery&, event: HighlightEvent) {
    let layer .= q.layers[event.index];
    let inherited = min(layer.inherited,q.active.len);
    if event.finished {
        var complete = true;
        for i in q.active[inherited..] {
            if q.marks[i].end > event.at { complete = false; break; }
        }
        if complete { return; }
    }
    // Preserve unfinished captures as a linked stack. Each mark is in
    // at most one dormant layer, even for interleaved combined ranges.
    while q.active.len > inherited {
        let i = q.active.pop();
        q.next[i] = layer.dormant;
        layer.dormant = i;
    }
    end_highlights(q,event.at);
}

// Precedence applies to highlights added during this advance only.
// Leaving a combined injection can shorten the stack while processing
// this byte. Recomputing the boundary would drop an enclosing scope.
fn start_highlight(q: HighlightQuery&, index: i64, previous: i64) {
    let end = q.marks[index].end;
    var at = q.active.len;
    while at > previous {
        at -= 1;
        let prior = q.marks[q.active[at]].end;
        if prior > end { continue; }
        if prior == end {
            if q.scopes[index] >= 0 { q.active[at] = index; }
            else {
                for j in at+1..q.active.len { q.active[j-1] = q.active[j]; }
                let _ = q.active.pop();
            }
        } else if q.scopes[index] >= 0 {
            q.active.push(index);
            var j = q.active.len-1;
            while j > at { q.active[j] = q.active[j-1]; j -= 1; }
            q.active[at] = index;
        }
        return;
    }
    if q.scopes[index] >= 0 { q.active.push(index); }
}

// An event may end a highlight, start one or both. Process every capture
// at the same offset before reporting the next visible range.
fn highlight_offset(q: const HighlightQuery&, event: HighlightEvent) -> i64 {
    if q.active.len == 0 { return event.at; }
    min(event.at,q.marks[q.active[q.active.len-1]].end)
}

fn advance_highlights(q: HighlightQuery&, peeked: HighlightEvent) -> HighlightEvent {
    var event = peeked;
    let at = highlight_offset(q,event);
    end_highlights(q,at);
    let previous = q.active.len;
    var local = -1;
    var first = true;
    while event.at == at && event.kind != HighlightKind.Done {
        let id = event.index;
        if event.kind == HighlightKind.Enter { enter_highlights(q,id); }
        else if event.kind == HighlightKind.Exit { exit_highlights(q,event); }
        else if q.marks[id].pattern == LOCAL_REFERENCE { local = id; }
        else if q.marks[id].pattern != LOCAL_BOUNDARY {
            if !first { start_highlight(q,id,previous); }
            else if q.scopes[id] >= 0 {
                q.active.push(id);
                first = false;
            }
        }
        event = next_highlight(q);
    }
    if local >= 0 && q.scopes[local] >= 0 { start_highlight(q,local,previous); }
    event
}

// The caller binds one scope index to each mark, using -1 for a capture
// with no style in this theme. q.active contains indices into both arrays.
fn highlights_at(q: HighlightQuery&, pos: i64) {
    var event = next_highlight(q);
    while highlight_offset(q,event) <= pos {
        event = advance_highlights(q,event);
    }
}
