// Port of tree-house's injection query traversal. Each layer owns a span
// of the original source. Disjoint combined ranges are parsed together, with
// interpolation nodes excluded unless a pattern requests their inclusion.
namespace ts;
import std;
import platform.linux;
import core.syntax;
import core.line_ending;
import core.syntax.query_result;
import core.syntax.transport;
import core.syntax.injection_labels;

var layer_serial: i64 = 0;
// Identities from here on depend on the revision and the ranges, and smaller
// ones are only serial numbers.
const LASTING_LAYER = 4611686018427387904;

struct Layer {
    language: i64 = -1,
    start: i64,
    end: i64,
    parent: i64 = -1,
    depth: i64 = 0,
    id: i64 = -1,
    first: i64 = 0,
    past: i64 = 0,
}

// Both the display and the command paths can visit thousands of small
// injections. Bound the storage used by complete layers and their ranges,
// including scratch ranges used to resolve overlapping injections.
struct LayerLimits {
    layers: i64,
    spans: i64,
}

fn layer_limits() -> LayerLimits {
    let budget = min(unix::document_limit(),MAX_PAYLOAD);
    let layer = [Layer { .. }];
    let span = [Span { .. }];
    LayerLimits { layers: budget/bytes_of(layer).len, spans: budget/bytes_of(span).len }
}

struct Candidate {
    language: i64 = -1,
    start: i64, end: i64, index: i64, pattern: i64, used: bool = false,
    same_match: bool = false, sequence: i64 = -1,
}
fn layer_ranges(layer: Layer, spans: const Span[:]) -> const Span[:] {
    if layer.past == layer.first { return spans[..0]; }
    if layer.past == layer.first + 1 && spans[layer.first].start == layer.start &&
       spans[layer.first].end == layer.end { return spans[..0]; }
    return spans[layer.first..layer.past];
}

fn layer_source(layer: Layer, spans: const Span[:], text: const u8[:], revision: i64) -> Source {
    Source {
        language: layer.language, text: text[layer.start..layer.end],
        revision: if layer.parent < 0 { revision } else { -1 }, base: layer.start, ranges: layer_ranges(layer,spans),
        layer: layer.id, injected: layer.parent >= 0,
    }
}

fn layer_query(layer: Layer, spans: const Span[:], text: const u8[:], kind: Kind,
               first: i64, past: i64, revision: i64, out: Capture[>..]&, newline: i64 = -1) -> bool {
    let a = max(first,layer.start);
    let b = min(past,layer.end);
    let source = layer_source(layer,spans,text,revision);
    b >= a && captures_of(source,kind,a-layer.start,b-layer.start,out,newline)
}

// tree-house's injection query searches the first two lines of the
// captured node. Quoted and indented strings can precede the marker.
fn injection_shebang(text: const u8[:]) -> i64,bool {
    let end = hx::next_line(text,hx::next_line(text,0));
    var at = 0;
    while at < end {
        let marker = find(text[at..end],"#!");
        if marker < 0 { break; }
        at += marker;
        let id,found = syntax::shebang_marker(text[at..end]);
        if found { return id,true; }
        at += 2;
    }
    return -1,false;
}

fn candidates(text: const u8[:], group: const Capture[:], first: i64, out: Candidate[>..]&,
              unavailable: bool) {
    var id = -1;
    var explicit = false;
    for &capture in group {
        if capture.name == "injection.filename" {
            id = syntax::detect(text[capture.start..capture.end],"");
            explicit = true;
        } else if capture.name == "injection.shebang" {
            let language,found = injection_shebang(text[capture.start..capture.end]);
            id = language;
            explicit = found;
        } else if capture.name == "injection.language" {
            id = injection_language(text[capture.start..capture.end]);
            explicit = true;
        }
    }
    if explicit && id < 0 { return; }
    let begin = out.len;
    for &capture,i in group {
        if capture.name != "injection.content" || capture.end <= capture.start { continue; }
        let language = if id >= 0 { id } else { capture.injection };
        if language < 0 || (!unavailable && !available(language)) { continue; }
        out.push(Candidate { language: language, start: capture.start, end: capture.end,
                             index: first + i, pattern: capture.pattern, .. });
    }
    // Multiple content captures from a single query match describe one
    // disjoint syntax layer, even without the injection.combined setting.
    if out.len > begin+1 { for j in begin..out.len { out[j].same_match = true; } }
}

fn include_content(c: const Capture&, spans: Span[>..]&, limit: i64, sequence: i64 = -1) -> bool {
    var start = c.start;
    if !c.include_children {
        for child in children[c.child_first..c.child_end] {
            // Zero-width nodes such as Markdown block_continuation
            // exclude no bytes. Splitting at one breaks child selection.
            if child.start >= child.end || (!child.named && c.include_unnamed) { continue; }
            if child.start > start {
                if spans.len >= limit { return false; }
                spans.push(Span { start: start, end: child.start, sequence: sequence, .. });
            }
            start = max(start,child.end);
        }
    }
    if c.end > start {
        if spans.len >= limit { return false; }
        spans.push(Span { start: start, end: c.end, sequence: sequence, .. });
    }
    true
}

// A nested injection must not reintroduce a portion of text deliberately
// omitted by its host, such as a template interpolation between two spans.
fn restrict_spans(host: Layer, spans: Span[>..]&, first: i64, limit: i64) -> bool {
    if first == spans.len || host.first == host.past ||
       (host.first+1 == host.past && spans[host.first].start == host.start &&
        spans[host.first].end == host.end) { return true; }
    var clipped: Span[>..] = [];
    var j = host.first;
    var high = host.past;
    while high-j > 8 {
        let mid = j+(high-j)/2;
        if spans[mid].end <= spans[first].start { j = mid+1; } else { high = mid; }
    }
    for s in spans[first..] {
        while j < host.past && spans[j].end <= s.start { j += 1; }
        var k = j;
        let capture = clipped.len;
        while k < host.past && spans[k].start < s.end {
            let from = max(s.start,spans[k].start);
            let to = min(s.end,spans[k].end);
            if from < to {
                if clipped.len > capture && clipped[clipped.len-1].end == from {
                    clipped[clipped.len-1].end = to;
                } else {
                    if clipped.len >= limit-first { return false; }
                    clipped.push(Span { start: from, end: to, sequence: s.sequence, .. });
                }
            }
            k += 1;
        }
    }
    spans.pop_n(spans.len-first);
    spans.append(clipped);
    true
}

fn visible_content(spans: const Span[:], first: i64, past: i64) -> bool {
    for s in spans { if s.end > first && s.start < past { return true; } }
    false
}

fn source_order(a: Candidate, b: Candidate) -> bool {
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end > b.end; }
    if a.pattern != b.pattern { return a.pattern > b.pattern; }
    a.index > b.index
}

// tree-house/src/injections_query.rs. A match excluding its children
// only competes with identical matches. Including children also puts
// nested content in competition, with later query patterns tried first.
fn prioritize(queue: Candidate[>..]&, results: const Capture[:], host: Layer,
              spans: Span[>..]&, limit: i64) -> bool {
    sort(queue) { a,b => source_order(a,b) };
    let scratch = spans.len;
    var first = 0;
    while first < queue.len {
        let outer = queue[first];
        var past = first;
        var nested = false;
        while past < queue.len && queue[past].start == outer.start && queue[past].end == outer.end {
            let item .= results[queue[past].index];
            if item.include_children || item.include_unnamed { nested = true; }
            past += 1;
        }
        if nested {
            while past < queue.len && queue[past].end <= outer.end { past += 1; }
        }
        if !nested || past == first+1 {
            queue[first].sequence = first;
            for i in first+1..past { queue[i].used = true; }
            first = past;
            continue;
        }
        sort(queue[first..past]) { a,b =>
            a.pattern > b.pattern || (a.pattern == b.pattern && source_order(a,b))
        };
        // Compare with the last *included range*, not the full bounding
        // box. A combined host can split a macro across several lines,
        // with another injection in between. Preserve the order in which
        // the cursor will encounter the accepted ranges.
        for i in first..past {
            let item .= queue[i];
            let n = spans.len;
            var at = n;
            if n > scratch && spans[n-1].end > item.start && spans[n-1].start < item.end {
                if spans[n-1].start <= item.start { item.used = true; continue; }
                at = scratch;
                var end = n;
                while at < end {
                    let mid = at+(end-at)/2;
                    if spans[mid].end <= item.start { at = mid+1; } else { end = mid; }
                }
                if at < n && spans[at].start < item.end { item.used = true; continue; }
            }
            if !include_content(results[item.index],spans,limit,i) || !restrict_spans(host,spans,n,limit) {
                spans.pop_n(spans.len-scratch);
                return false;
            }
            if n == spans.len { item.used = true; continue; }
            if at < n {
                reverse(spans[at..n]);
                reverse(spans[n..]);
                reverse(spans[at..]);
            }
        }
        var sequence = first;
        for span in spans[scratch..] {
            let entry .= queue[span.sequence];
            if entry.sequence < 0 { entry.sequence = sequence; sequence += 1; }
        }
        spans.pop_n(spans.len-scratch);
        // Keep layer creation in source order for byte lookups.
        sort(queue[first..past]) { a,b => source_order(a,b) };
        first = past;
    }
    true
}

fn add_children(parent: i64, text: const u8[:], results: const Capture[:],
                layers: Layer[>..]&, spans: Span[>..]&, view_start: i64, view_end: i64,
                unavailable: bool, limits: LayerLimits, revision: i64 = -1) -> bool {
    var queue: Candidate[>..] = [];
    var first = 0;
    while first < results.len {
        var past = first + 1;
        while past < results.len && results[past].group == results[first].group { past += 1; }
        candidates(text,results[first..past],first,queue,unavailable);
        first = past;
    }
    let host = layers[parent];
    if !prioritize(queue,results,host,spans,limits.spans) { return false; }
    for c,i in queue {
        if c.used { continue; }
        if layers.len >= limits.layers { return false; }
        let item .= results[c.index];
        var layer = Layer { language: c.language, start: c.start, end: c.end, parent: parent,
                            depth: host.depth + 1, first: spans.len, .. };
        var fits = include_content(item,spans,limits.spans,c.sequence);
        if fits && (item.combined || c.same_match) {
            for j in i+1..queue.len {
                let other .= queue[j];
                if other.used || other.language != c.language || other.pattern != c.pattern { continue; }
                if !item.combined && results[other.index].group != item.group { continue; }
                if !include_content(results[other.index],spans,limits.spans,other.sequence) {
                    fits = false;
                    break;
                }
                other.used = true;
                layer.end = other.end;
            }
        }
        if !fits || !restrict_spans(host,spans,layer.first,limits.spans) {
            spans.pop_n(spans.len-layer.first);
            return false;
        }
        layer.past = spans.len;
        if !visible_content(spans[layer.first..],view_start,view_end) {
            spans.pop_n(spans.len-layer.first);
            continue;
        }
        var ancestor = parent;
        var cycle = false;
        while ancestor >= 0 {
            let outer .= layers[ancestor];
            // Each query is confined to its host. Once the source range
            // shrinks, no more distant ancestor can be an exact cycle.
            if outer.start != layer.start || outer.end != layer.end { break; }
            if outer.language == layer.language { cycle = true; break; }
            ancestor = outer.parent;
        }
        if !cycle {
            layer.id = layer_identity(layer,spans[layer.first..],revision);
            layers.push(layer);
        } else { spans.pop_n(spans.len-layer.first); }
    }
    true
}

// The same injection of an unchanged document keeps its identity, and with
// it the tree in the worker, when a later frame resolves the layers again.
fn layer_identity(layer: Layer, spans: const Span[:], revision: i64) -> i64 {
    layer_serial += 1;
    if revision < 0 { return layer_serial; }
    request_key([revision,layer.language,layer.start,layer.end],spans) | LASTING_LAYER
}

// injection.combined needs the full query even for a single visible
// doc comment. Cache the resolved children, including their immutable
// layer ids, so scrolling can reuse both the ranges and the child tree.
// Syntax commands may also need metadata for languages without parsers.
root struct InjectionIndex {
    generation: i64 = -1,
    revision: i64 = -1,
    layers: Layer[>..] = [],
    spans: Span[>..] = [],
}
var display_index = InjectionIndex {};
var metadata_index = InjectionIndex {};

fn indexed_children(index: const InjectionIndex&, revision: i64, first: i64, past: i64,
                    layers: Layer[>..]&, spans: Span[>..]&) -> bool {
    if revision < 0 || index.generation != generation || revision != index.revision ||
       index.layers.len == 0 || index.layers[0].language != layers[0].language ||
       index.layers[0].end != layers[0].end { return false; }
    // A cached root already fit within both budgets. A viewport can
    // only remove layers and ranges from this set.
    for &item in index.layers[1..] {
        if item.start >= past { break; }
        if item.end <= first { continue; }
        let pieces = index.spans[item.first..item.past];
        if !visible_content(pieces,first,past) { continue; }
        var child = item;
        child.first = spans.len;
        spans.append(pieces);
        child.past = spans.len;
        layers.push(child);
    }
    true
}

fn index_children(index: InjectionIndex&, root: Layer, text: const u8[:], revision: i64,
                  results: const Capture[:], unavailable: bool, limits: LayerLimits) -> bool {
    // At most one node per capture and one more range per excluded child.
    // Larger inputs fall back to resolving only the requested viewport.
    if revision < 0 || revision >= PREVIEW_REVISION_BASE ||
       results.len > 32767 || results.len+children.len > 65536 { return false; }
    index.layers.clear();
    index.spans.clear();
    index.layers.push(root);
    index.revision = -1;
    if !add_children(0,text,results,index.layers,index.spans,0,text.len,unavailable,limits,revision) {
        return false;
    }
    index.revision = revision;
    index.generation = generation;
    true
}

fn layers(language: const u8[:], text: const u8[:], first: i64, past: i64, revision: i64,
          out: Layer[>..]&, spans: Span[>..]&, unavailable: bool = false) -> bool {
    layers(syntax::language_id(language),text,first,past,revision,out,spans,unavailable)
}

fn layers(language: i64, text: const u8[:], first: i64, past: i64, revision: i64,
          out: Layer[>..]&, spans: Span[>..]&, unavailable: bool = false) -> bool {
    if unavailable { return indexed_layers(metadata_index,language,text,first,past,revision,out,spans,true); }
    indexed_layers(display_index,language,text,first,past,revision,out,spans,false)
}

// A later pattern can displace an entire injection even when it
// matches outside the requested viewport. For example, a fenced code
// block replaces the general comment injection for a JSDoc document.
// Examine the containing matches before filtering the final layers.
// Combined patterns also need all sibling matches in the host tree.
fn query_injections(layer: Layer, spans: const Span[:], text: const u8[:],
                    first: i64, past: i64, revision: i64, results: Capture[>..]&) -> bool,bool {
    var from = max(first,layer.start);
    var to = min(past,layer.end);
    if !layer_query(layer,spans,text,Kind.Injections,from,to,revision,results) { return false,false; }
    var expanded = false;
    while true {
        var a = from;
        var b = to;
        var combined = false;
        for &c in results {
            if c.combined {
                combined = true;
                a = layer.start;
                b = layer.end;
                break;
            }
            if !expanded && c.name == "injection.content" && (c.include_children || c.include_unnamed) {
                a = min(a,c.start);
                b = max(b,c.end);
            }
        }
        if a == from && b == to { return true,combined; }
        results.clear();
        if !layer_query(layer,spans,text,Kind.Injections,a,b,revision,results) {
            // Recover the narrower matches and their child ranges if the
            // wider response could not fit in the query buffer.
            results.clear();
            return layer_query(layer,spans,text,Kind.Injections,from,to,revision,results),false;
        }
        if combined { return true,true; }
        expanded = true;
        from = a;
        to = b;
    }
}

fn push_root(out: Layer[>..]&, language: i64, text: const u8[:], revision: i64) {
    let root = Layer { language: language, start: 0, end: text.len, .. };
    out.push(root);
    out[out.len-1].id = layer_identity(root,no_ranges,revision);
}

// Append the children of a layer that are visible in a part of it, also those
// without a parser. Return the part that was searched in the end: patterns
// with injection.combined need the whole layer.
fn find_children(stack: Layer[>..]&, parent: i64, spans: Span[>..]&, text: const u8[:],
                 first: i64, past: i64, revision: i64) -> i64, i64, bool {
    let layer = stack[parent];
    var results: Capture[>..] = [];
    let ok,combined = query_injections(layer,spans,text,first,past,revision,results);
    let from = if combined { layer.start } else { first };
    let until = if combined { layer.end } else { past };
    if ok { let _ = add_children(parent,text,results,stack,spans,from,until,true,layer_limits(),revision); }
    return from,until,ok;
}

fn indexed_layers(index: InjectionIndex&, language: i64, text: const u8[:],
                  first: i64, past: i64, revision: i64, out: Layer[>..]&, spans: Span[>..]&,
                  unavailable: bool) -> bool {
    if text.len > source_limit() { return false; }
    if parser_for(language,parser_role(revision),revision) < 0 { return false; }
    // Even callers without a persistent revision reuse the tree across
    // related queries of this layer stack.
    push_root(out,language,text,revision);
    let limits = layer_limits();
    var i = if indexed_children(index,revision,first,past,out,spans) { 1 } else { 0 };
    var results: Capture[>..] = [];
    while i < out.len {
        let layer = out[i];
        results.clear();
        let ok,combined = query_injections(layer,spans,text,first,past,revision,results);
        if ok {
            if i != 0 || !combined || !index_children(index,layer,text,revision,results,unavailable,limits) ||
               !indexed_children(index,revision,first,past,out,spans) {
                if !add_children(i,text,results,out,spans,first,past,unavailable,limits,revision) { break; }
            }
        }
        i += 1;
    }
    true
}
