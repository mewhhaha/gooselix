// Port of tree-house's injection query traversal. Each layer owns a span
// of the original source. Disjoint combined ranges are parsed together, with
// interpolation nodes excluded unless a pattern requests their inclusion.
namespace ts;
import std;
import core.syntax;
import core.line_ending;
import core.syntax.query_result;
import core.syntax.transport;
import core.search.matcher;
import core.search.compiler;

var layer_serial: i64 = 0;

struct Layer {
    language: u8[..64] = "",
    start: i64,
    end: i64,
    parent: i64 = -1,
    origin: Origin = Origin {},
    depth: i64 = 0,
    id: i64 = -1,
    first: i64 = 0,
    past: i64 = 0,
}

struct Candidate {
    language: u8[..64] = "",
    start: i64, end: i64, index: i64, pattern: i64, used: bool = false,
    same_match: bool = false,
}
struct InjectionMatch { language: i64 = -1, start: i64 = 0, length: i64 = 0 }
struct Alias { name: u8[..96] = "", result: InjectionMatch = InjectionMatch {} }
struct InjectionPattern { language: i64, starts: u64, first: i64, past: i64 }
var aliases: Alias[>..] = [];
var alias_patterns: InjectionPattern[>..] = [];
var alias_literals: u8[>..] = [];
var alias_generation: i64 = -1;

// Most configured expressions are plain case-sensitive literals. Reuse
// the regex compiler's plan for those, and its possible leading bytes for
// the rest. A mask collision only causes an extra full regex match.
fn injection_patterns() {
    aliases.clear();
    aliases.resize(512,Alias {});
    alias_patterns.clear();
    alias_literals.clear();
    var regex = hxre::Program {};
    var err: u8[>..] = [];
    for n in syntax::language_count() {
        let i = syntax::configured_id(n);
        let pattern = syntax::language(i).injection_regex;
        if pattern.len == 0 { continue; }
        err.clear();
        if !syntax::compile_injection(regex,pattern,err) { continue; }
        let first = alias_literals.len;
        var starts: u64 = 0;
        if regex.literal.len > 0 && regex.literal.len <= 96 && !regex.ascii_fold && regex.boundaries == 0 {
            alias_literals.append(regex.literal);
            starts = 1 << (regex.literal[0]&63);
        } else if regex.filter_start || regex.prefixes.len > 0 || regex.symbols.len > 0 {
            for yes,b in regex.leading { if yes { starts |= 1 << (b&63); } }
        }
        alias_patterns.push(InjectionPattern { language:i, starts:starts, first:first, past:alias_literals.len });
    }
    alias_generation = syntax::generation;
}

fn injection_language(name: const u8[:]) -> i64 {
    injection_match(name).language
}

fn injection_match(name: const u8[:]) -> InjectionMatch {
    // Fence info strings can include long option lists. Match the whole
    // label without retaining oversized strings in the hot alias table.
    if name.len == 0 { return InjectionMatch {}; }
    let id = syntax::language_id(name);
    if id >= 0 { return InjectionMatch { language:id, length:name.len, .. }; }
    if alias_generation != syntax::generation { injection_patterns(); }
    // Keep accepting new aliases after a file with many distinct fences.
    let first = (hash(name)&511) as i64;
    var slot = first;
    for offset in 4 {
        let i = (first+offset)&511;
        if aliases[i].name.len == 0 { slot = i; break; }
        if aliases[i].name == name { return aliases[i].result; }
    }
    var bytes: u64 = 0;
    for b in name { bytes |= 1 << (b&63); }
    var regex = hxre::Program {};
    var machine = hxre::Machine {};
    var err: u8[>..] = [];
    var best = InjectionMatch {};
    for pattern in alias_patterns {
        if pattern.starts != 0 && (pattern.starts&bytes) == 0 { continue; }
        var start = 0;
        var length = pattern.past-pattern.first;
        if length > 0 {
            if length <= best.length { continue; }
            start = find(name,alias_literals[pattern.first..pattern.past]);
            if start < 0 { continue; }
        } else {
            err.clear();
            if !syntax::compile_injection(regex,syntax::language(pattern.language).injection_regex,err) { continue; }
            let hit = hxre::find_match(regex,machine,name,0,name.len,false);
            if hit.start < 0 { continue; }
            start = hit.start;
            length = hit.end-hit.start;
        }
        if length > best.length {
            best = InjectionMatch { language:pattern.language, start:start, length:length };
            if length == name.len { break; }
        }
    }
    if name.len <= aliases[slot].name.cap {
        aliases[slot].name.clear();
        aliases[slot].name.append(name);
        aliases[slot].result = best;
    }
    best
}

fn layer_ranges(layer: Layer, spans: const Span[:]) -> const Span[:] {
    if layer.past == layer.first { return spans[..0]; }
    if layer.past == layer.first + 1 && spans[layer.first].start == layer.start &&
       spans[layer.first].end == layer.end { return spans[..0]; }
    return spans[layer.first..layer.past];
}

fn layer_query(layer: Layer, spans: const Span[:], text: const u8[:], kind: const u8[:],
               first: i64, past: i64, revision: i64, out: Capture[>..]&, newline: i64 = -1) -> bool {
    let a = max(first,layer.start);
    let b = min(past,layer.end);
    if b < a { return false; }
    return query_ranges(layer.language,text[layer.start..layer.end],kind,a-layer.start,b-layer.start,
                        out,if layer.parent < 0 { revision } else { -1 },
                        layer_ranges(layer,spans),layer.start,newline,layer.id,layer.parent >= 0,layer.origin);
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
        let name = if id >= 0 { syntax::language_name(id) } else { capture.property[..] };
        if name.len == 0 || name.len > 64 { continue; }
        if !available(name) && (!unavailable || syntax::language_id(name) < 0) { continue; }
        var c = Candidate { start: capture.start, end: capture.end,
                            index: first + i, pattern: capture.pattern, .. };
        c.language.append(name);
        out.push(c);
    }
    // Multiple content captures from a single query match describe one
    // disjoint syntax layer, even without the injection.combined setting.
    if out.len > begin+1 { for j in begin..out.len { out[j].same_match = true; } }
}

fn include_content(c: const Capture&, spans: Span[>..]&) {
    var start = c.start;
    if !c.include_children {
        for child in children[c.child_first..c.child_end] {
            // Zero-width nodes such as Markdown block_continuation
            // exclude no bytes. Splitting at one breaks child selection.
            if child.start >= child.end || (!child.named && c.include_unnamed) { continue; }
            if child.start > start { spans.push(Span { start: start, end: child.start, .. }); }
            start = max(start,child.end);
        }
    }
    if c.end > start { spans.push(Span { start: start, end: c.end, .. }); }
}

// A nested injection must not reintroduce a portion of text deliberately
// omitted by its host, such as a template interpolation between two spans.
fn restrict_spans(host: Layer, spans: Span[>..]&, first: i64) {
    if host.first == host.past ||
       (host.first+1 == host.past && spans[host.first].start == host.start &&
        spans[host.first].end == host.end) { return; }
    var clipped: Span[>..] = [];
    var j = host.first;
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
                } else { clipped.push(Span { start: from, end: to, .. }); }
            }
            k += 1;
        }
    }
    spans.pop_n(spans.len-first);
    spans.append(clipped);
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

// tree-house's InjectionQuery::execute. For nested content which includes
// children, later patterns take precedence, even if the more specific
// match starts inside the outer one (e.g. the object inside Rust json!).
// A host omitting children leaves room for independent nested injections.
fn prioritize(queue: Candidate[>..]&, results: const Capture[:]) {
    sort(queue) { a,b => source_order(a,b) };
    var occupied: Span[>..] = [];
    var first = 0;
    while first < queue.len {
        var past = first + 1;
        while past < queue.len && queue[past].end <= queue[first].end { past += 1; }
        if past == first+1 { first = past; continue; }
        let outer .= results[queue[first].index];
        if outer.include_children || outer.include_unnamed {
            sort(queue[first..past]) { a,b =>
                a.pattern > b.pattern || (a.pattern == b.pattern && source_order(a,b))
            };
        }
        occupied.clear();
        for i in first..past {
            let item .= queue[i];
            var left = 0;
            var right = occupied.len;
            while left < right {
                let mid = (left+right)/2;
                if occupied[mid].end <= item.start { left = mid+1; } else { right = mid; }
            }
            if left < occupied.len && occupied[left].start < item.end {
                item.used = true;
                continue;
            }
            let n = occupied.len;
            include_content(results[item.index],occupied);
            if n == occupied.len { item.used = true; }
            else if n != left {
                sort(occupied) { a,b => a.start < b.start };
            }
        }
        sort(queue[first..past]) { a,b => source_order(a,b) };
        first = past;
    }
}

fn add_children(parent: i64, text: const u8[:], results: const Capture[:],
                layers: Layer[>..]&, spans: Span[>..]&, view_start: i64, view_end: i64,
                unavailable: bool = false, capacity: i64 = 0, revision: i64 = -1) {
    var queue: Candidate[>..] = [];
    var first = 0;
    while first < results.len {
        var past = first + 1;
        while past < results.len && results[past].group == results[first].group { past += 1; }
        candidates(text,results[first..past],first,queue,unavailable);
        first = past;
    }
    prioritize(queue,results);
    let limit = if capacity > 0 { capacity } else if unavailable { 2048 } else { 128 };
    let host = layers[parent];
    var origin = host.origin;
    var previous = host.start;
    for c,i in queue {
        if c.used || layers.len >= limit { continue; }
        let item .= results[c.index];
        var layer = Layer { language: c.language, start: c.start, end: c.end, parent: parent,
                            depth: host.depth + 1, first: spans.len, .. };
        include_content(item,spans);
        if item.combined || c.same_match {
            for j in i+1..queue.len {
                let other .= queue[j];
                if other.used || other.language != c.language || other.pattern != c.pattern { continue; }
                if !item.combined && results[other.index].group != item.group { continue; }
                include_content(results[other.index],spans);
                other.used = true;
                layer.end = other.end;
            }
        }
        restrict_spans(host,spans,layer.first);
        layer.past = spans.len;
        if !visible_content(spans[layer.first..],view_start,view_end) {
            spans.pop_n(spans.len-layer.first);
            continue;
        }
        var ancestor = parent;
        var cycle = false;
        while ancestor >= 0 {
            let outer .= layers[ancestor];
            if outer.language == layer.language && outer.start == layer.start && outer.end == layer.end {
                cycle = true;
                break;
            }
            ancestor = outer.parent;
        }
        if !cycle {
            // Children are visited in source order. Advance from the
            // preceding origin to avoid rescanning long single lines.
            if document_coordinates && layer.start > previous {
                let piece = text[previous..layer.start];
                if piece.len >= 4096 && hx::lines_indexed(text.len,revision) {
                    origin.row = hx::line_number(text,layer.start,revision);
                    origin.column = layer.start-hx::line_pos(text,origin.row,revision);
                } else {
                    let rows = hx::count_newlines(piece,piece.len);
                    origin.row += rows;
                    if rows == 0 { origin.column += piece.len; }
                    else { origin.column = piece.len-hx::line_start(piece,piece.len); }
                }
                previous = layer.start;
            }
            layer.origin = origin;
            layer_serial += 1;
            layer.id = layer_serial;
            layers.push(layer);
        } else { spans.pop_n(spans.len-layer.first); }
    }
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
                    layers: Layer[>..]&, spans: Span[>..]&, unavailable: bool) -> bool {
    if revision < 0 || index.generation != generation || revision != index.revision ||
       index.layers.len == 0 || index.layers[0].language != layers[0].language ||
       index.layers[0].end != layers[0].end { return false; }
    let limit = if unavailable { 2048 } else { 128 };
    for &item in index.layers[1..] {
        if layers.len >= limit || item.start >= past { break; }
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
                  results: const Capture[:], unavailable: bool) -> bool {
    // At most one node per capture and one more range per excluded child.
    // Larger inputs fall back to resolving only the requested viewport.
    if revision < 0 || revision >= PREVIEW_REVISION_BASE ||
       results.len > 32767 || results.len+children.len > 65536 { return false; }
    index.layers.clear();
    index.spans.clear();
    index.layers.push(root);
    add_children(0,text,results,index.layers,index.spans,0,text.len,unavailable,results.len+1,revision);
    index.revision = revision;
    index.generation = generation;
    true
}

fn layers(language: const u8[:], text: const u8[:], first: i64, past: i64, revision: i64,
          out: Layer[>..]&, spans: Span[>..]&, unavailable: bool = false) -> bool {
    if unavailable { return indexed_layers(metadata_index,language,text,first,past,revision,out,spans,true); }
    indexed_layers(display_index,language,text,first,past,revision,out,spans,false)
}

fn indexed_layers(index: InjectionIndex&, language: const u8[:], text: const u8[:],
                  first: i64, past: i64, revision: i64, out: Layer[>..]&, spans: Span[>..]&,
                  unavailable: bool) -> bool {
    if !installed() || text.len > source_limit { return false; }
    if parser_for(language,parser_role(revision),revision) < 0 { return false; }
    // Stable for this immutable layer stack only. Even callers without a
    // persistent revision reuse the tree across related syntax queries.
    layer_serial += 1;
    var root = Layer { start: 0, end: text.len, id: layer_serial, .. };
    root.language.append(language);
    out.push(root);
    var i = if indexed_children(index,revision,first,past,out,spans,unavailable) { 1 } else { 0 };
    var results: Capture[>..] = [];
    while i < out.len {
        let layer = out[i];
        results.clear();
        if layer.depth < 8 && layer_query(layer,spans,text,"injections",first,past,revision,results) {
            // Combined injections form a single parse across non-contiguous
            // source ranges. A viewport crossing one of these ranges needs
            // its siblings, even when they lie outside the current screen.
            var combined = false;
            for &c in results { if c.combined { combined = true; break; } }
            if combined && (first > layer.start || past < layer.end) {
                results.clear();
                if !layer_query(layer,spans,text,"injections",layer.start,layer.end,revision,results) {
                    combined = false;
                    results.clear();
                    let _ = layer_query(layer,spans,text,"injections",first,past,revision,results);
                }
            }
            if i != 0 || !combined || !index_children(index,layer,text,revision,results,unavailable) ||
               !indexed_children(index,revision,first,past,out,spans,unavailable) {
                add_children(i,text,results,out,spans,first,past,unavailable,0,revision);
            }
        }
        i += 1;
    }
    true
}
