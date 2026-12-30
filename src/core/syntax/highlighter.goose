// Port of the tree-house highlighter used by helix-core. Resolve nested
// scope precedence, local references and rainbow brackets in source order.
// Expose scope names to the renderer so theme changes need no reparse.
namespace ts;
import std;
import core.syntax;
import platform.linux;
import core.syntax.layers;
import core.syntax.query_result;

const LOCAL_REFERENCE = 1000000;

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

fn mark_limit() -> i64 {
    let exemplar = [Mark { .. }];
    unix::document_limit()/bytes_of(exemplar).len
}

fn mark(out: Mark[>..]&, start: i64, end: i64, name: const u8[:], pattern: i64, subtree: i64 = 0) {
    if start >= end || name.len == 0 || name.len > 96 { return; }
    var token = Mark { start: start, end: end, pattern: pattern, index: out.len, subtree: subtree, .. };
    token.name.append(name);
    out.push(token);
}

struct Scope { end: i64, parent: i64, inherit: bool }
struct Definition { scope: i64, kind: i64, next: i64 }

fn identifier_bucket(text: const u8[:]) -> i64 {
    var hash = 0;
    for c in text { hash = (hash * 33 + c) & 1023; }
    hash
}

// Return whether every visible reference is resolved independently of
// declarations before the beginning of this query window.
fn references(text: const u8[:], captures: const Capture[:], first: i64, past: i64,
              out: Mark[>..]&, locals: Span[>..]&, edge: i64 = 0) -> bool {
    var order: Ordered[>..] = [];
    source_order(captures,order);
    var scopes: Scope[>..] = [Scope { end: text.len, parent: -1, inherit: true }];
    var defs: Definition[>..] = [];
    var buckets: i64[1024] = [-1;1024];
    // Tree-house builds the whole scope map before it resolves uses.
    // The last definition for a name wins even at earlier positions,
    // where it blocks fallback to a definition from an outer scope.
    var scope = 0;
    for event in order {
        let c .= captures[event.index];
        while scope > 0 && c.start >= scopes[scope].end { scope = scopes[scope].parent; }
        if c.name == "local.scope" {
            scopes.push(Scope { end: c.end, parent: scope, inherit: c.inherit });
            scope = scopes.len-1;
        } else if starts_with(c.name,"local.definition.") {
            let bucket = (identifier_bucket(text[c.start..c.end])+scope) & 1023;
            defs.push(Definition { scope: scope, kind: event.index, next: buckets[bucket] });
            buckets[bucket] = defs.len-1;
        }
    }

    var i = 0;
    var entered = 0;
    scope = 0;
    var complete = true;
    while i < order.len {
        let start = order[i].start;
        let end = order[i].end;
        if start >= past { break; }
        while scope > 0 && start >= scopes[scope].end { scope = scopes[scope].parent; }
        var reference = false;
        var definition = false;
        while i < order.len && order[i].start == start && order[i].end == end {
            let cap .= captures[order[i].index];
            if cap.name == "local.scope" {
                entered += 1;
                scope = entered;
            } else if cap.name == "local.reference" { reference = true; }
            else if starts_with(cap.name,"local.definition.") { definition = true; }
            else { reference = false; }
            i += 1;
        }
        if end <= first || (!definition && !reference) { continue; }
        let word = text[start..end];
        let hash = identifier_bucket(word);
        var parent = scope;
        var found = -1;
        while parent >= 0 {
            var n = buckets[(hash+parent)&1023];
            while n >= 0 {
                let def = defs[n];
                if def.scope == parent {
                    let c .= captures[def.kind];
                    if text[c.start..c.end] == word { found = def.kind; break; }
                }
                n = def.next;
            }
            if found >= 0 || !scopes[parent].inherit { break; }
            parent = scopes[parent].parent;
        }
        if found < 0 {
            if parent < 0 && edge > 0 { complete = false; }
            continue;
        }
        let c .= captures[found];
        if start >= c.start { locals.push(Span { start: start, end: end, .. }); }
        if reference && start >= c.end { mark(out,start,end,c.name[17..],LOCAL_REFERENCE); }
    }
    complete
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
    let limit = mark_limit();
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
        if out.len >= limit { return; }
        mark(out,cap.start,cap.end,name,2000000);
    }
}

// A viewport only needs declarations that can still be visible at its
// leading edge. Retain those declarations across nearby scrolls and edits
// to the visible suffix. Requery all open scopes so changed closing braces
// and scope-inheritance properties always come from the current parse.
struct Prefix {
    language: i64 = -1,
    revision: i64, size: i64,
    start: i64, edge: i64, stored: i64,
    defs: i64, count: i64,
    scopes: i64, depth: i64,
    used: i64,
}
const PREFIX_BYTES = 16*1024*1024;
const PREFIX_LIMIT = 4;
const PREFIX_PAGE = 65536;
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
    prefix_source[old.start..prefix_source.len-old.stored].move_from(prefix_source[old.start+old.stored..]);
    prefix_source.pop_n(old.stored);
    prefix_definitions[old.defs..prefix_definitions.len-old.count].move_from(prefix_definitions[old.defs+old.count..]);
    prefix_definitions.pop_n(old.count);
    prefix_scopes[old.scopes..prefix_scopes.len-old.depth].move_from(prefix_scopes[old.scopes+old.depth..]);
    prefix_scopes.pop_n(old.depth);
    for &entry in prefixes {
        if entry.start > old.start { entry.start -= old.stored; }
        if entry.defs > old.defs { entry.defs -= old.count; }
        if entry.scopes > old.scopes { entry.scopes -= old.depth; }
    }
}

// Queries for consecutive windows include their enclosing scopes. Use
// those scopes to test visibility, but retain each declaration only in
// the window containing its first byte.
fn prefix_declarations(caps: const Capture[:], from: i64, until: i64, edge: i64,
                       definitions: Capture[>..]&, scopes: i64[>..]&) -> bool {
    let limit = min(300000,capture_limit());
    var order: Ordered[>..] = [];
    for &c,i in caps {
        if c.start < c.end && c.start < until &&
           (c.name == "local.scope" || starts_with(c.name,"local.definition.")) {
            order.push(Ordered { start: c.start, end: c.end, pattern: c.pattern, index: i });
        }
    }
    sort(order) { a,b => ordered(a,b) };
    var ends: i64[>..] = [];
    for event in order {
        let c .= caps[event.index];
        while ends.len > 0 && ends[ends.len-1] <= c.start { ends.pop_n(1); }
        if c.name == "local.scope" {
            ends.push(c.end);
            if c.start >= from && c.end > edge {
                if definitions.len+scopes.len >= limit { return false; }
                scopes.push(c.start);
            }
        } else if c.start >= from && c.end <= edge && starts_with(c.name,"local.definition.") &&
                  (ends.len == 0 || ends[ends.len-1] > edge) {
            if definitions.len+scopes.len >= limit { return false; }
            definitions.push(c);
        }
    }
    true
}

fn save_prefix(language: i64, text: const u8[:], edge: i64, revision: i64,
               definitions: const Capture[:], scopes: const i64[:], remember_text: bool = true) {
    let metadata = bytes_of(definitions).len+bytes_of(scopes).len;
    let limit = min(PREFIX_BYTES,unix::document_limit());
    if metadata > limit { return; }
    // A transaction can prove this prefix unchanged even if the source
    // cannot be retained for later byte-for-byte comparisons.
    let stored = if remember_text && edge+metadata <= limit { edge } else { 0 };
    let n = stored+metadata;
    while prefixes.len >= PREFIX_LIMIT || prefix_bytes()+n > limit { evict_prefix(); }
    prefix_clock += 1;
    let entry = Prefix { language: language, revision: revision, size: text.len, start: prefix_source.len,
                         edge: edge, stored: stored,
                         defs: prefix_definitions.len, count: definitions.len,
                         scopes: prefix_scopes.len, depth: scopes.len, used: prefix_clock, .. };
    prefixes.push(entry);
    prefix_source.append(text[..stored]);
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

fn matching_prefix(language: i64, text: const u8[:], first: i64, revision: i64,
                   distance: i64 = 16384) -> i64 {
    var best = -1;
    for &entry,i in prefixes {
        if entry.language != language || entry.edge > first || first-entry.edge > distance { continue; }
        if entry.revision != revision &&
           unchanged_prefix(entry.revision,revision,entry.size,text.len) < entry.edge &&
           (entry.stored != entry.edge || text[..entry.edge] != prefix_source[entry.start..entry.start+entry.edge]) {
            continue;
        }
        if best < 0 || prefixes[best].edge < entry.edge ||
           (prefixes[best].edge == entry.edge && prefixes[best].used < entry.used) { best = i; }
    }
    best
}

// Query forward from a known prefix. The overlapping scopes in the first
// page give the current ending of every earlier definition's scope.
fn gather_prefix(layer: Layer, spans: const Span[:], text: const u8[:], edge: i64,
                 revision: i64, slot: i64, definitions: Capture[>..]&, scopes: i64[>..]&) -> bool {
    var page: Capture[>..] = [];
    var from = 0;
    if slot >= 0 && prefixes[slot].edge < edge {
        let entry = prefixes[slot];
        if layer_query(layer,spans,text,"locals",entry.edge,edge,revision,page) &&
           scopes_match(page,entry.edge,prefix_scopes[entry.scopes..entry.scopes+entry.depth]) {
            // An enclosing pattern can return captures outside the query
            // window. Earlier definitions already belong to the cache.
            var count = 0;
            for i in page.len {
                if page[i].end <= entry.edge { continue; }
                if count < i { page[count] = page[i]; }
                count += 1;
            }
            page.pop_n(page.len-count);
            if page.len+entry.count > capture_limit() { return false; }
            page.append(prefix_definitions[entry.defs..entry.defs+entry.count]);
            if !prefix_declarations(page,0,edge,edge,definitions,scopes) { return false; }
            prefix_clock += 1;
            prefixes[slot].used = prefix_clock;
            return true;
        }
    }
    while from < edge {
        var until = min(edge,from+PREFIX_PAGE);
        while until < edge && (text[until]&192) == 128 { until += 1; }
        page.clear();
        if !layer_query(layer,spans,text,"locals",from,until,revision,page) { return false; }
        if !prefix_declarations(page,from,until,edge,definitions,scopes) { return false; }
        from = until;
    }
    true
}

fn local_marks(layer: Layer, spans: const Span[:], text: const u8[:], first: i64,
               past: i64, revision: i64, marks: Mark[>..]&, locals: Span[>..]&,
               dump: bool, edges: i64[>..]&) {
    if prefix_generation != generation {
        prefixes.clear();
        prefix_source.clear();
        prefix_definitions.clear();
        prefix_scopes.clear();
        prefix_generation = generation;
    }
    var caps: Capture[>..] = [];
    let large = !dump && layer.parent < 0 && revision >= 0 && first > 16384;
    let slot = if large { matching_prefix(layer.language,text,first,revision) } else { -1 };
    if slot >= 0 {
        let entry = prefixes[slot];
        if layer_query(layer,spans,text,"locals",entry.edge,past,revision,caps) &&
           caps.len+entry.count <= capture_limit() &&
           scopes_match(caps,entry.edge,prefix_scopes[entry.scopes..entry.scopes+entry.depth]) {
            caps.append(prefix_definitions[entry.defs..entry.defs+entry.count]);
            prefix_clock += 1;
            prefixes[slot].used = prefix_clock;
            prefixes[slot].revision = revision;
            prefixes[slot].size = text.len;
            let _ = references(text,caps,first,past,marks,locals);
            return;
        }
        caps.clear();
    }
    if !large {
        let until = if layer.end-layer.start <= 65536 { layer.end } else { past };
        if layer_query(layer,spans,text,"locals",layer.start,until,revision,caps) {
            // The highlighter sees references and discard captures even
            // when they supply no style. Each still starts a dump span.
            if dump {
                for &c in caps {
                    if c.start < c.end && c.name != "local.scope" && !starts_with(c.name,"local.definition.") {
                        edges.push(c.start);
                    }
                }
            }
            let _ = references(text,caps,first,past,marks,locals);
        }
        return;
    }
    var edge = first-4096;
    while edge > 0 && (text[edge]&192) == 128 { edge -= 1; }
    var definitions: Capture[>..] = [];
    var scopes: i64[>..] = [];
    if edge <= PREFIX_PAGE && layer_query(layer,spans,text,"locals",0,past,revision,caps) {
        if prefix_declarations(caps,0,edge,edge,definitions,scopes) {
            save_prefix(layer.language,text,edge,revision,definitions,scopes);
        }
        let _ = references(text,caps,first,past,marks,locals);
        return;
    }

    // A large document can have millions of local captures. Most visible
    // names can be resolved within the enclosing function. In that case
    // earlier declarations cannot change the result, even after an edit.
    caps.clear();
    if !layer_query(layer,spans,text,"locals",edge,past,revision,caps) { return; }
    let before = marks.len;
    if references(text,caps,first,past,marks,locals,edge) { return; }

    // Otherwise scan the prefix in bounded windows. Keep the viewport's
    // own result if any request fails. No unbounded response is required.
    var nearby = matching_prefix(layer.language,text,edge,revision,2*PREFIX_PAGE);
    if nearby < 0 && edge > 2*PREFIX_PAGE {
        // A jump deep into the file often precedes a backward scroll.
        // Retain a second checkpoint one page earlier without duplicating
        // the source bytes.
        var earlier = edge-PREFIX_PAGE;
        while earlier > 0 && (text[earlier]&192) == 128 { earlier -= 1; }
        if !gather_prefix(layer,spans,text,earlier,revision,-1,definitions,scopes) { return; }
        save_prefix(layer.language,text,earlier,revision,definitions,scopes,false);
        nearby = matching_prefix(layer.language,text,edge,revision,2*PREFIX_PAGE);
        definitions.clear();
        scopes.clear();
    }
    if !gather_prefix(layer,spans,text,edge,revision,nearby,definitions,scopes) { return; }
    save_prefix(layer.language,text,edge,revision,definitions,scopes);
    if definitions.len > 0 && caps.len+definitions.len <= capture_limit() {
        marks.pop_n(marks.len-before);
        locals.clear();
        caps.append(definitions);
        let _ = references(text,caps,first,past,marks,locals);
    }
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
fn include_mark(out: Mark[>..]&, ranges: const Span[:], m: const Mark&, capacity: i64) -> bool {
    if ranges.len == 0 {
        if out.len >= capacity { return false; }
        out.push(m);
        return true;
    }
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
        if clipped.start < clipped.end {
            if out.len >= capacity { return false; }
            out.push(clipped);
        }
        low += 1;
    }
    true
}

// A parent and its only child can cover identical source bytes (for
// example TypeScript predefined_type and its anonymous "void" token).
// Group each node by subtree size before applying pattern precedence.
// A resolved local name has size zero.
fn mark_before(a: const Mark&, b: const Mark&) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    if a.subtree != b.subtree { return a.subtree > b.subtree; }
    if a.pattern != b.pattern { return a.pattern < b.pattern; }
    a.index < b.index
}

fn layer_marks(layer: Layer, spans: const Span[:], text: const u8[:], first: i64, past: i64,
               revision: i64, out: Mark[>..]&, dump: bool, edges: i64[>..]&, child_spans: const Span[:]) -> bool {
    var marks: Mark[>..] = [];
    if !raw_marks(layer,spans,text,first,past,revision,marks,dump,edges) { return false; }
    resolve_marks(marks,layer_ranges(layer,spans),out,child_spans)
}

fn raw_marks(layer: Layer, spans: const Span[:], text: const u8[:], first: i64, past: i64,
             revision: i64, marks: Mark[>..]&, dump: bool, edges: i64[>..]&) -> bool {
    var highlights: Capture[>..] = [];
    if !layer_query(layer,spans,text,"highlights",first,past,revision,highlights) { return false; }
    var locals: Span[>..] = [];
    // Resolve definitions before the viewport. The root and enclosing
    // local scopes are included by Tree-sitter's overlapping byte range.
    local_marks(layer,spans,text,first,past,revision,marks,locals,dump,edges);
    let limit = mark_limit();
    for &c in highlights {
        if c.end <= first || c.start >= past { continue; }
        if c.negative_local && local_identifier(locals,c.start,c.end) { continue; }
        if dump && starts_with(c.name,"_") { edges.push(c.start); }
        if marks.len >= limit { return false; }
        mark(marks,c.start,c.end,c.name,c.pattern,c.subtree);
    }
    true
}

fn resolve_marks(marks: Mark[>..]&, ranges: const Span[:], out: Mark[>..]&,
                 child_spans: const Span[:] = no_ranges) -> bool {
    let before = out.len;
    let capacity = mark_limit();
    var child = 0;
    var limit = 0;
    sort(marks) { a,b => mark_before(a,b) };
    var i = 0;
    while i < marks.len {
        // The last capture for a span wins unless a resolved local
        // overrides it. Older helpers only return whole matches, so
        // approximate that order by subtree size and pattern index.
        var best = i;
        let start = marks[i].start;
        let end = marks[i].end;
        while i < marks.len && marks[i].start == start && marks[i].end == end {
            if capture_order {
                if marks[i].subtree == 0 || (marks[best].subtree > 0 && marks[i].index > marks[best].index) {
                    best = i;
                }
                i += 1;
                continue;
            }
            let subtree = marks[i].subtree;
            var latest = marks[i].index;
            while i+1 < marks.len && marks[i+1].start == start && marks[i+1].end == end &&
                  marks[i+1].subtree == subtree {
                i += 1;
                latest = max(latest,marks[i].index);
            }
            if latest >= marks[best].index || marks[i].pattern > marks[best].pattern { best = i; }
            i += 1;
        }
        // The query iterator yields a host capture starting at the
        // injection boundary, but consumes interior ones while the
        // child layer owns their bytes.
        while child < child_spans.len && child_spans[child].start < start {
            limit = max(limit,child_spans[child].end);
            child += 1;
        }
        if end > limit && !starts_with(marks[best].name,"_") &&
           !include_mark(out,ranges,marks[best],capacity) {
            out.pop_n(out.len-before);
            return false;
        }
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
    highlights(syntax::language_id(language),text,first,past,revision,colors,out)
}

fn highlights(language: i64, text: const u8[:], first: i64, past: i64,
              revision: i64, colors: i64, out: Mark[>..]&) -> bool {
    var stack: Layer[>..] = [];
    var spans: Span[>..] = [];
    if !layers(language,text,first,past,revision,stack,spans) { return false; }
    var unused: i64[>..] = [];
    return highlight_stack(stack,spans,text,first,past,revision,colors,out,false,unused);
}

// A full-file capture dump uses the metadata stack, which includes
// injection boundaries even for a missing child parser. A viewport
// only needs its visible layers and never collects event positions.
fn highlight_stack(stack: const Layer[:], spans: const Span[:], text: const u8[:], first: i64,
                   past: i64, revision: i64, colors: i64, out: Mark[>..]&,
                   dump: bool, edges: i64[>..]&) -> bool {
    var parsed = false;
    let begin = out.len;
    let budget = unix::document_limit();
    let event = [RainbowCapture { .. }];
    let event_limit = budget/bytes_of(event).len;
    var events: RainbowCapture[>..] = [];
    var captures: Capture[>..] = [];
    var children: Span[>..] = [];
    var next = 1;
    for layer,i in stack {
        children.clear();
        // Layer construction visits parents breadth first. The ranges of
        // a combined injection can interleave with other children.
        while next < stack.len && stack[next].parent == i {
            let item = stack[next];
            children.append(spans[item.first..item.past]);
            next += 1;
        }
        sort(children) { a,b => a.start < b.start };
        if dump {
            if (layer.past-layer.first)*2 > budget/8-edges.len { return false; }
            for span in spans[layer.first..layer.past] {
                edges.push(span.start);
                edges.push(span.end);
            }
        }
        // A dump may add one event per local or highlight capture.
        if dump && 2*capture_limit() > budget/8-edges.len { return false; }
        if layer_marks(layer,spans,text,first,past,revision,out,dump,edges,children) { parsed = true; }
        if colors <= 0 { continue; }
        captures.clear();
        if layer_query(layer,spans,text,"rainbows",first,past,revision,captures) {
            for &c in captures {
                if c.start >= c.end || c.start >= past || c.end <= first { continue; }
                let scope = c.name == "rainbow.scope";
                if !scope && c.name != "rainbow.bracket" { continue; }
                if events.len >= event_limit { break; }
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
