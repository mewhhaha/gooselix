// Port of tree-house's injection query traversal. Each layer owns a span
// of the original source. Disjoint combined ranges are parsed together, with
// interpolation nodes excluded unless a pattern requests their inclusion.
namespace ts;
import std;
import core.syntax;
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
struct Alias { name: u8[..96] = "", language: i64 }
var aliases: Alias[>..] = [];
var alias_generation: i64 = -1;

fn injection_language(name: const u8[:]) -> i64 {
    if alias_generation != generation { aliases.clear(); alias_generation = generation; }
    if name.len == 0 || name.len > 96 { return -1; }
    let id = syntax::language_id(name);
    if id >= 0 { return id; }
    for seen in aliases { if seen.name == name { return seen.language; } }
    var regex = hxre::Program {};
    var machine = hxre::Machine {};
    var err: u8[>..] = [];
    var best = -1;
    var longest = 0;
    for i in syntax::language_count() {
        let lang = syntax::language(i);
        if lang.injection_regex.len == 0 { continue; }
        err.clear();
        if !hxre::compile(regex,lang.injection_regex,false,false,err) { continue; }
        let hit = hxre::find_match(regex,machine,name,0,name.len,false);
        if hit.start >= 0 && hit.end - hit.start > longest {
            longest = hit.end - hit.start;
            best = i;
        }
    }
    if aliases.len < 512 {
        var entry = Alias { language: best, .. };
        entry.name.append(name);
        aliases.push(entry);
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
                        layer_ranges(layer,spans),layer.start,newline,layer.id);
}

fn candidates(text: const u8[:], group: const Capture[:], first: i64, out: Candidate[>..]&,
              unavailable: bool) {
    var id = -1;
    for &capture in group {
        if capture.name == "injection.filename" {
            id = syntax::detect(text[capture.start..capture.end],"");
        } else if capture.name == "injection.shebang" {
            id = syntax::detect("",text[capture.start..capture.end]);
        } else if capture.name == "injection.language" {
            id = injection_language(trim(text[capture.start..capture.end]));
        }
    }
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
                unavailable: bool = false) {
    var queue: Candidate[>..] = [];
    var first = 0;
    while first < results.len {
        var past = first + 1;
        while past < results.len && results[past].group == results[first].group { past += 1; }
        candidates(text,results[first..past],first,queue,unavailable);
        first = past;
    }
    prioritize(queue,results);
    let limit = if unavailable { 2048 } else { 128 };
    let host = layers[parent];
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
            layer_serial += 1;
            layer.id = layer_serial;
            layers.push(layer);
        } else { spans.pop_n(spans.len-layer.first); }
    }
}

fn layers(language: const u8[:], text: const u8[:], first: i64, past: i64, revision: i64,
          out: Layer[>..]&, spans: Span[>..]&, unavailable: bool = false) -> bool {
    if text.len > MAX_PAYLOAD || parser_for(language) < 0 { return false; }
    // Stable for this immutable layer stack only. Even callers without a
    // persistent revision reuse the tree across related syntax queries.
    layer_serial += 1;
    var root = Layer { start: 0, end: text.len, id: layer_serial, .. };
    root.language.append(language);
    out.push(root);
    var i = 0;
    var results: Capture[>..] = [];
    while i < out.len {
        let layer = out[i];
        results.clear();
        if layer.depth < 8 && layer_query(layer,spans,text,"injections",first,past,revision,results) {
            // Combined injections form a single parse across non-contiguous
            // source ranges. A viewport crossing one of these ranges needs
            // its siblings, even when they lie outside the current screen.
            var combined = false;
            if first > layer.start || past < layer.end {
                for &c in results { if c.combined { combined = true; break; } }
            }
            if combined {
                results.clear();
                if !layer_query(layer,spans,text,"injections",layer.start,layer.end,revision,results) {
                    results.clear();
                    let _ = layer_query(layer,spans,text,"injections",first,past,revision,results);
                }
            }
            add_children(i,text,results,out,spans,first,past,unavailable);
        }
        i += 1;
    }
    true
}
