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
        // A scope capture may span the whole file. Only identifiers
        // that are defined or referenced on screen need a string hash.
        if definition < 0 && (!reference || end <= first || start >= past) { continue; }
        let word = text[start..end];
        let scope = scopes[scopes.len-1];
        let bucket = identifier_bucket(word);
        if definition >= 0 {
            if end > first && start < past { locals.push(Span { start: start, end: end, .. }); }
            defs.push(Definition { first: start, past: end, scope_end: scope.end,
                                   kind: definition, next: buckets[bucket] });
            buckets[bucket] = defs.len-1;
        } else {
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

// helix-core/src/syntax.rs::rainbow_highlights_uncached runs a single
// query iterator across all injections. A script inside an HTML element,
// for example, starts with both enclosing scopes already on the stack.
struct RainbowCapture {
    start: i64, end: i64, layer: i64, pattern: i64,
    scope: bool, include_children: bool, subtree: i64,
    parent_start: i64, parent_subtree: i64,
}

fn rainbow_before(a: const RainbowCapture&, b: const RainbowCapture&) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    if a.layer != b.layer { return a.layer < b.layer; }
    if a.subtree != b.subtree { return a.subtree > b.subtree; }
    a.pattern < b.pattern
}

fn rainbows(captures: RainbowCapture[>..]&, colors: i64, out: Mark[>..]&) {
    sort(captures) { a,b => rainbow_before(a,b) };
    var stack: i64[>..] = [];
    var name: u8[>..] = [];
    for &cap,i in captures {
        while stack.len > 0 && captures[stack[stack.len-1]].end <= cap.start { stack.pop_n(1); }
        if cap.scope { stack.push(i); continue; }
        if stack.len == 0 { continue; }
        let scope .= captures[stack[stack.len-1]];
        // An ancestor with the same start cannot also have the same
        // subtree size. This identifies a parent without exposing native
        // pointers. Older adapters omit the parent metadata.
        if !scope.include_children && cap.parent_subtree >= 0 &&
           (cap.layer != scope.layer || cap.parent_start != scope.start ||
            cap.parent_subtree != scope.subtree) { continue; }
        name.clear();
        format(name,"rainbow.",(stack.len-1) % colors);
        mark(out,cap.start,cap.end,name,2000000);
    }
}

// A viewport only needs declarations that can still be visible at its
// leading edge. Retain those declarations across nearby scrolls and edits
// to the visible suffix. Requery all open scopes so changed closing braces
// and scope-inheritance properties always come from the current parse.
struct Prefix {
    language: u8[..64] = "",
    revision: i64,
    start: i64, edge: i64,
    defs: i64, count: i64,
    scopes: i64, depth: i64,
    used: i64,
}
const PREFIX_BYTES = 16*1024*1024;
const PREFIX_LIMIT = 4;
var prefixes: Prefix[>..] = [];
var prefix_source: u8[>..] = [];
var prefix_generation: i64 = -1;
var prefix_clock: i64 = 0;
var prefix_definitions: Capture[>..] = [];
var prefix_scopes: i64[>..] = [];

fn prefix_bytes() -> i64 {
    prefix_source.len+bytes_of(prefix_definitions).len+bytes_of(prefix_scopes).len
}

fn evict_prefix() {
    var victim = 0;
    for &entry,i in prefixes {
        if entry.used < prefixes[victim].used { victim = i; }
    }
    let old = prefixes[victim];
    prefixes[victim] = prefixes[prefixes.len-1];
    prefixes.pop_n(1);
    prefix_source[old.start..prefix_source.len-old.edge].move_from(prefix_source[old.start+old.edge..]);
    prefix_source.pop_n(old.edge);
    prefix_definitions[old.defs..prefix_definitions.len-old.count].move_from(prefix_definitions[old.defs+old.count..]);
    prefix_definitions.pop_n(old.count);
    prefix_scopes[old.scopes..prefix_scopes.len-old.depth].move_from(prefix_scopes[old.scopes+old.depth..]);
    prefix_scopes.pop_n(old.depth);
    for &entry in prefixes {
        if entry.start > old.start { entry.start -= old.edge; }
        if entry.defs > old.defs { entry.defs -= old.count; }
        if entry.scopes > old.scopes { entry.scopes -= old.depth; }
    }
}

fn save_prefix(language: const u8[:], text: const u8[:], edge: i64, revision: i64,
               caps: const Capture[:]) {
    if edge > PREFIX_BYTES { return; }
    var definitions: Capture[>..] = [];
    var scopes: i64[>..] = [];
    var order: Ordered[>..] = [];
    source_order(caps,order);
    var ends: i64[>..] = [];
    for event in order {
        if event.start >= edge { break; }
        let c .= caps[event.index];
        while ends.len > 0 && ends[ends.len-1] <= c.start { ends.pop_n(1); }
        if c.name == "local.scope" {
            ends.push(c.end);
            if c.end > edge { scopes.push(c.start); }
        } else if c.end <= edge && starts_with(c.name,"local.definition.") &&
                  (ends.len == 0 || ends[ends.len-1] > edge) {
            definitions.push(c);
        }
    }
    let n = edge+bytes_of(definitions).len+bytes_of(scopes).len;
    if n > PREFIX_BYTES { return; }
    while prefixes.len >= PREFIX_LIMIT || prefix_bytes()+n > PREFIX_BYTES { evict_prefix(); }
    prefix_clock += 1;
    var entry = Prefix { revision: revision, start: prefix_source.len, edge: edge,
                         defs: prefix_definitions.len, count: definitions.len,
                         scopes: prefix_scopes.len, depth: scopes.len, used: prefix_clock, .. };
    entry.language.append(language);
    prefixes.push(entry);
    prefix_source.append(text[..edge]);
    prefix_definitions.append(definitions);
    prefix_scopes.append(scopes);
}

fn scopes_match(caps: const Capture[:], edge: i64, expected: const i64[:]) -> bool {
    var starts: i64[>..] = [];
    for &c in caps {
        if c.start < edge && c.end > edge && c.name == "local.scope" { starts.push(c.start); }
    }
    sort(starts) { a,b => a < b };
    starts == expected
}

fn matching_prefix(language: const u8[:], text: const u8[:], first: i64, revision: i64) -> i64 {
    var best = -1;
    for &entry,i in prefixes {
        if entry.language != language || entry.edge > first || first-entry.edge > 16384 { continue; }
        if entry.revision != revision && text[..entry.edge] != prefix_source[entry.start..entry.start+entry.edge] {
            continue;
        }
        if best < 0 || prefixes[best].edge < entry.edge ||
           (prefixes[best].edge == entry.edge && prefixes[best].used < entry.used) { best = i; }
    }
    best
}

fn local_captures(layer: Layer, spans: const Span[:], text: const u8[:], first: i64,
                  past: i64, revision: i64, caps: Capture[>..]&) -> bool {
    if prefix_generation != generation {
        prefixes.clear();
        prefix_source.clear();
        prefix_definitions.clear();
        prefix_scopes.clear();
        prefix_generation = generation;
    }
    let large = layer.parent < 0 && revision >= 0 && first > 16384;
    let slot = if large { matching_prefix(layer.language,text,first,revision) } else { -1 };
    if slot >= 0 {
        let entry = prefixes[slot];
        if layer_query(layer,spans,text,"locals",entry.edge,past,revision,caps) &&
           scopes_match(caps,entry.edge,prefix_scopes[entry.scopes..entry.scopes+entry.depth]) {
            caps.append(prefix_definitions[entry.defs..entry.defs+entry.count]);
            prefix_clock += 1;
            prefixes[slot].used = prefix_clock;
            prefixes[slot].revision = revision;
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
// node use query order. Local names have size zero.
fn mark_before(a: const Mark&, b: const Mark&) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    if a.subtree != b.subtree { return a.subtree > b.subtree; }
    if a.pattern != b.pattern { return a.pattern < b.pattern; }
    a.index < b.index
}

fn layer_marks(layer: Layer, spans: const Span[:], text: const u8[:], first: i64, past: i64,
               revision: i64, out: Mark[>..]&) -> bool {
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
    var events: RainbowCapture[>..] = [];
    var captures: Capture[>..] = [];
    for layer,i in stack {
        if layer_marks(layer,spans,text,first,past,revision,out) { parsed = true; }
        if colors <= 0 { continue; }
        captures.clear();
        if layer_query(layer,spans,text,"rainbows",first,past,revision,captures) {
            for &c in captures {
                if c.start >= c.end || c.start >= past || c.end <= first { continue; }
                let scope = c.name == "rainbow.scope";
                if !scope && c.name != "rainbow.bracket" { continue; }
                events.push(RainbowCapture {
                    start: c.start, end: c.end, layer: i, pattern: c.pattern,
                    scope: scope, include_children: c.include_children, subtree: c.subtree,
                    parent_start: c.parent_start, parent_subtree: c.parent_subtree
                });
            }
        }
    }
    if stack.len > 1 { merge_marks(out,begin); }
    // A rainbow style patches the existing syntax style. Never discard an
    // exact-span punctuation capture just because its color is overlaid.
    if events.len > 0 { rainbows(events,colors,out); }
    parsed
}
