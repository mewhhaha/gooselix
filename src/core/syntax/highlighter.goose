// Port of the tree-house highlighter used by helix-core. Resolve nested
// scope precedence, local references and rainbow brackets in source order.
// Expose scope names to the renderer so theme changes need no reparse.
namespace ts;
import std;
import core.syntax.layers;
import core.syntax.query_result;

struct Mark {
    start: i64, end: i64,
    name: u8[..96] = "",
    pattern: i64,
    index: i64 = 0,
    subtree: i64 = 0,
}

struct Ordered {
    start: i64, end: i64, pattern: i64, index: i64,
}

fn ordered(a: Ordered, b: Ordered) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    if a.pattern != b.pattern { return a.pattern < b.pattern; }
    return a.index < b.index;
}

fn source_order(caps: const Capture[:], order: Ordered[>..]&) {
    for &c,i in caps {
        if c.start < c.end {
            order.push(Ordered { start: c.start, end: c.end, pattern: c.pattern, index: i });
        }
    }
    sort(order) { a,b => ordered(a,b) };
}

fn mark(out: Mark[>..]&, start: i64, end: i64, name: const u8[:], pattern: i64, subtree: i64 = 0) {
    if start >= end || name.len == 0 || name.len > 96 { return; }
    var token = Mark { start: start, end: end, pattern: pattern, index: out.len, subtree: subtree, .. };
    token.name.append(name);
    out.push(token);
}

struct Scope { end: i64, barrier: i64 }
struct Definition { first: i64, past: i64, scope_end: i64, kind: i64, next: i64 }

fn identifier_bucket(text: const u8[:]) -> i64 {
    var hash = 0;
    for c in text { hash = (hash * 33 + c) & 1023; }
    hash
}

fn references(text: const u8[:], captures: const Capture[:], first: i64, past: i64,
              out: Mark[>..]&, locals: Span[>..]&) {
    var order: Ordered[>..] = [];
    source_order(captures,order);
    var scopes: Scope[>..] = [Scope { end: text.len, barrier: 0 }];
    var defs: Definition[>..] = [];
    var buckets: i64[1024] = [-1;1024];
    var i = 0;
    while i < order.len {
        let start = order[i].start;
        let end = order[i].end;
        while scopes.len > 1 && start >= scopes[scopes.len-1].end { scopes.pop_n(1); }
        var reference = false;
        var definition = -1;
        while i < order.len && order[i].start == start && order[i].end == end {
            let at = order[i].index;
            let cap .= captures[at];
            if cap.name == "local.scope" {
                let barrier = if cap.property == "false" { start } else { scopes[scopes.len-1].barrier };
                scopes.push(Scope { end: end, barrier: barrier });
            } else if cap.name == "local.reference" { reference = true; }
            else if starts_with(cap.name,"local.definition.") { definition = at; }
            else if cap.name == "_" { reference = false; }
            i += 1;
        }
        let word = text[start..end];
        let scope = scopes[scopes.len-1];
        let bucket = identifier_bucket(word);
        if definition >= 0 {
            if end > first && start < past { locals.push(Span { start: start, end: end, .. }); }
            defs.push(Definition { first: start, past: end, scope_end: scope.end,
                                   kind: definition, next: buckets[bucket] });
            buckets[bucket] = defs.len-1;
        } else if reference && end > first && start < past {
            var n = buckets[bucket];
            while n >= 0 {
                let def = defs[n];
                if def.first < scope.barrier { break; }
                if def.scope_end >= end && def.past <= start && text[def.first..def.past] == word {
                    locals.push(Span { start: start, end: end, .. });
                    mark(out,start,end,captures[def.kind].name[17..],1000000);
                    break;
                }
                n = def.next;
            }
        }
    }
}

fn rainbows(captures: const Capture[:], colors: i64, out: Mark[>..]&) {
    var order: Ordered[>..] = [];
    source_order(captures,order);
    var ends: i64[>..] = [];
    var name: u8[>..] = [];
    for entry in order {
        let cap .= captures[entry.index];
        while ends.len > 0 && ends[ends.len-1] <= cap.start { ends.pop_n(1); }
        if cap.name == "rainbow.scope" { ends.push(cap.end); }
        else if cap.name == "rainbow.bracket" && ends.len > 0 {
            name.clear();
            format(name,"rainbow.",(ends.len-1) % colors);
            mark(out,cap.start,cap.end,name,2000000);
        }
    }
}

// A viewport only needs declarations that can still be visible at its
// leading edge. Retain those declarations across nearby scrolls and edits
// to the visible suffix. Requery all open scopes so changed closing braces
// and scope-inheritance properties always come from the current parse.
var prefix_language: u8[..64] = [];
var prefix_source: u8[>..] = [];
var prefix_revision: i64 = -1;
var prefix_generation: i64 = -1;
var prefix_definitions: Capture[>..] = [];
var prefix_scopes: i64[>..] = [];

fn save_prefix(language: const u8[:], text: const u8[:], edge: i64, revision: i64,
               caps: const Capture[:]) {
    prefix_source.clear();
    prefix_source.append(text[..edge]);
    prefix_language.clear();
    prefix_language.append(language);
    prefix_revision = revision;
    prefix_definitions.clear();
    prefix_scopes.clear();
    var order: Ordered[>..] = [];
    source_order(caps,order);
    var ends: i64[>..] = [];
    for event in order {
        if event.start >= edge { break; }
        let c .= caps[event.index];
        while ends.len > 0 && ends[ends.len-1] <= c.start { ends.pop_n(1); }
        if c.name == "local.scope" {
            ends.push(c.end);
            if c.end > edge { prefix_scopes.push(c.start); }
        } else if c.end <= edge && starts_with(c.name,"local.definition.") &&
                  (ends.len == 0 || ends[ends.len-1] > edge) {
            prefix_definitions.push(c);
        }
    }
}

fn scopes_match(caps: const Capture[:], edge: i64) -> bool {
    var starts: i64[>..] = [];
    for &c in caps {
        if c.start < edge && c.end > edge && c.name == "local.scope" { starts.push(c.start); }
    }
    sort(starts) { a,b => a < b };
    starts == prefix_scopes
}

fn local_captures(layer: Layer, spans: const Span[:], text: const u8[:], first: i64,
                  past: i64, revision: i64, caps: Capture[>..]&) -> bool {
    if prefix_generation != generation {
        prefix_source.clear();
        prefix_language.clear();
        prefix_definitions.clear();
        prefix_scopes.clear();
        prefix_revision = -1;
        prefix_generation = generation;
    }
    let edge = prefix_source.len;
    let large = layer.parent < 0 && revision >= 0 && first > 16384;
    if large && prefix_language == layer.language && first >= edge && first-edge <= 16384 &&
       (revision == prefix_revision || text[..edge] == prefix_source) {
        if layer_query(layer,spans,text,"locals",edge,past,revision,caps) && scopes_match(caps,edge) {
            caps.append(prefix_definitions);
            prefix_revision = revision;
            return true;
        }
        caps.clear();
    }
    if layer_query(layer,spans,text,"locals",layer.start,past,revision,caps) {
        if large {
            var next = first-4096;
            while next > 0 && (text[next]&192) == 128 { next -= 1; }
            save_prefix(layer.language,text,next,revision,caps);
        }
        return true;
    }
    if large {
        // A very large prefix may exceed the native response budget.
        // Retain local highlighting in the viewport even in this case.
        caps.clear();
        return layer_query(layer,spans,text,"locals",first-4096,past,revision,caps);
    }
    false
}

fn local_identifier(locals: const Span[:], start: i64, end: i64) -> bool {
    var low = 0;
    var high = locals.len;
    while low < high {
        let mid = low + (high-low)/2;
        if locals[mid].start < start { low = mid+1; } else { high = mid; }
    }
    while low < locals.len && locals[low].start == start {
        if locals[low].end == end { return true; }
        low += 1;
    }
    false
}

// A token may span several included ranges. Highlight only the included
// source bytes, leaving host-language holes to the outer highlighter.
fn include_mark(out: Mark[>..]&, ranges: const Span[:], m: const Mark&) {
    if ranges.len == 0 { out.push(m); return; }
    var low = 0;
    var high = ranges.len;
    while low < high {
        let mid = low + (high-low)/2;
        if ranges[mid].end <= m.start { low = mid+1; } else { high = mid; }
    }
    while low < ranges.len && ranges[low].start < m.end {
        var clipped = m;
        clipped.start = max(m.start,ranges[low].start);
        clipped.end = min(m.end,ranges[low].end);
        if clipped.start < clipped.end { out.push(clipped); }
        low += 1;
    }
}

// A parent and its only child can cover identical source bytes (for
// example TypeScript predefined_type and its anonymous "void" token).
// Visit the parent first, then the child. Multiple captures of a single
// node use query order. Local names and rainbow overlays have size zero.
fn mark_before(a: const Mark&, b: const Mark&) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    if a.subtree != b.subtree { return a.subtree > b.subtree; }
    if a.pattern != b.pattern { return a.pattern < b.pattern; }
    a.index < b.index
}

fn layer_marks(layer: Layer, spans: const Span[:], text: const u8[:], first: i64, past: i64,
               revision: i64, colors: i64, out: Mark[>..]&) -> bool {
    var highlights: Capture[>..] = [];
    if !layer_query(layer,spans,text,"highlights",first,past,revision,highlights) { return false; }
    var marks: Mark[>..] = [];
    var captures: Capture[>..] = [];
    var locals: Span[>..] = [];
    // Resolve definitions before the viewport. The root and enclosing
    // local scopes are included by Tree-sitter's overlapping byte range.
    if local_captures(layer,spans,text,first,past,revision,captures) {
        references(text,captures,first,past,marks,locals);
    }
    for &c in highlights {
        if c.end <= first || c.start >= past { continue; }
        if c.negative_local && local_identifier(locals,c.start,c.end) { continue; }
        mark(marks,c.start,c.end,c.name,c.pattern,c.subtree);
    }
    captures.clear();
    if colors > 0 && layer_query(layer,spans,text,"rainbows",first,past,revision,captures) {
        rainbows(captures,colors,marks);
    }
    sort(marks) { a,b => mark_before(a,b) };
    let ranges = layer_ranges(layer,spans);
    for &m,i in marks {
        if i+1 < marks.len && marks[i+1].start == m.start && marks[i+1].end == m.end { continue; }
        if !starts_with(m.name,"_") { include_mark(out,ranges,m); }
    }
    true
}

// A language injection can capture exactly the same bytes as its
// host. Keep only the deepest capture in that case, preserving the
// existing drawing order for partially overlapping ranges.
fn merge_marks(out: Mark[>..]&, first: i64) {
    var order: Ordered[>..] = [];
    for i in first..out.len {
        let m .= out[i];
        order.push(Ordered { start: m.start, end: m.end, pattern: 0, index: i });
    }
    sort(order) { a,b => ordered(a,b) };
    for event,i in order {
        if i+1 < order.len && order[i+1].start == event.start && order[i+1].end == event.end {
            out[event.index].start = -1;
        }
    }
    var write = first;
    for read in first..out.len {
        if out[read].start < 0 { continue; }
        if read != write { out[write] = out[read]; }
        write += 1;
    }
    out.pop_n(out.len-write);
}

fn highlights(language: const u8[:], text: const u8[:], first: i64, past: i64,
              revision: i64, colors: i64, out: Mark[>..]&) -> bool {
    var stack: Layer[>..] = [];
    var spans: Span[>..] = [];
    if !layers(language,text,first,past,revision,stack,spans) { return false; }
    var parsed = false;
    let begin = out.len;
    for layer in stack {
        if layer_marks(layer,spans,text,first,past,revision,colors,out) { parsed = true; }
    }
    if stack.len > 1 { merge_marks(out,begin); }
    parsed
}
