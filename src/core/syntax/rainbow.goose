// helix-core/src/syntax.rs::rainbow_highlights_uncached. A single query
// iterator visits the brackets of all layers. A script inside an HTML
// element, for example, starts with both enclosing scopes on the stack.
namespace ts;
import std;
import core.syntax.layers;
import core.syntax.highlighter;
import core.syntax.highlight_events;
import core.syntax.query_result;

struct RainbowCapture {
    end: i64, layer: i64, start: i64,
    scope: bool, include_children: bool, subtree: i64,
    parent_start: i64, parent_subtree: i64,
}

// An ancestor with the same start cannot also have the same subtree size.
// This identifies the parent of a bracket without a reference to its node.
fn directly_inside(bracket: const RainbowCapture&, scope: const RainbowCapture&) -> bool {
    bracket.layer == scope.layer && bracket.parent_start == scope.start &&
    bracket.parent_subtree == scope.subtree
}

fn rainbow_query(q: HighlightQuery&, stack: const Layer[:], spans: const Span[:], text: const u8[:],
                 first: i64, past: i64, revision: i64, events: RainbowCapture[>..]&) -> bool {
    var captures: Capture[>..] = [];
    var next = 1;
    for layer, i in stack {
        let child = q.parts.len;
        if !injection_parts(q, stack, spans, i, first, next) { return false; }
        let begin = q.marks.len;
        captures.clear();
        if layer_query(layer, spans, text, Kind.Rainbows, first, past, revision, captures) {
            if captures.len > mark_limit()-begin { return false; }
            for &c in captures {
                let scope = c.name == "rainbow.scope";
                if c.start >= c.end || (!scope && c.name != "rainbow.bracket") { continue; }
                q.marks.push(Mark { start: c.start, end: c.end, pattern: c.pattern, index: events.len, .. });
                events.push(RainbowCapture {
                    start: c.start, end: c.end, layer: i, scope: scope,
                    include_children: c.include_children, subtree: c.subtree,
                    parent_start: c.parent_start, parent_subtree: c.parent_subtree
                });
            }
        }
        q.layers.push(HighlightLayer {
            parent: layer.parent, end: layer.end, at: begin, past: q.marks.len,
            child: child, child_end: q.parts.len, ..
        });
    }
    events.len > 0
}

fn rainbows(stack: const Layer[:], spans: const Span[:], text: const u8[:], first: i64, past: i64,
            revision: i64, colors: i64, out: Mark[>..]&) {
    var q = HighlightQuery {};
    var events: RainbowCapture[>..] = [];
    if !rainbow_query(q, stack, spans, text, first, past, revision, events) { return; }
    let limit = mark_limit();
    var open: i64[>..] = [];
    var name: u8[>..] = [];
    loop {
        let event = next_highlight(q);
        if event.kind == HighlightKind.Done { return; }
        if event.kind != HighlightKind.Capture { continue; }
        let i = q.marks[event.index].index;
        let cap .= events[i];
        while open.len > 0 && events[open[open.len-1]].end <= cap.start { open.pop_n(1); }
        if cap.scope { open.push(i); continue; }
        if open.len == 0 { continue; }
        let scope .= events[open[open.len-1]];
        if !scope.include_children && !directly_inside(cap, scope) { continue; }
        if out.len >= limit { return; }
        name.clear();
        format(name, "rainbow.", (open.len-1) % colors);
        mark(out, cap.start, cap.end, name, 2000000);
    }
}
