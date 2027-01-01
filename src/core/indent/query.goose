// Port of the syntax indentation engine in helix-core/src/indent.rs.
// A query is evaluated in the language at the proposed edit. Captures use
// byte ranges and node indices, including for embedded language layers.
namespace hx;

import std;
import core.syntax;
import core.syntax.node_range;
import core.syntax.layer_range;
import core.chars;
import core.comment;
import core.graphemes;
import core.line_ending;
import core.syntax.layers;
import core.syntax.query;
import core.syntax.query_result;
import core.syntax.transport;
import core.syntax.tree_sitter;

const INCREASE = 1;
const DECREASE = 2;
const INDENT_ALWAYS = 4;
const OUTDENT_ALWAYS = 8;
const HEADER_SCOPE = 16;
const EXTEND_SCOPE = 32;
const PREVENT_ONCE = 64;
const OPAQUE = 128;
// Every capture of a header-scoped pattern marks a body, even an outdent.
const BODY = 256;

struct Indentation {
    levels: i64 = 0,
    anchor: i64 = -1,
    prefix_start: i64 = -1,
}
struct IndentNode {
    flags: i64 = 0,
    anchor: i64 = -1,
    next: i64 = -1,
    last: i64 = -1,
}
struct IndentMemo {
    layer: i64 = -1,
    first: i64 = 0,
    past: i64 = 0,
    tab: i64 = 0,
    unit: i64 = 0,
    indent: Indentation = Indentation {},
}
root struct IndentTree {
    nodes: ts::Node[>..] = [],
    info: IndentNode[>..] = [],
    layers: ts::Layer[>..] = [],
    spans: ts::Span[>..] = [],
    captures: ts::Capture[>..] = [],
    changed: i64[>..] = [],
    active: i64 = -1,
    first: i64 = -1,
    past: i64 = -1,
    ready: bool = false,
    revision: i64 = -1,
    requested: i64 = -1,
    line: LineCursor = LineCursor {},
    // One hypothetical split, then up to four hybrid baseline lines.
    recent: IndentMemo[5] = [IndentMemo {}; 5],
}

fn indent_flag(name: const u8[:]) -> i64 {
    if name == "indent" { return INCREASE; }
    if name == "indent.always" { return INDENT_ALWAYS; }
    if name == "outdent" { return DECREASE; }
    if name == "outdent.always" { return OUTDENT_ALWAYS; }
    if name == "extend" { return EXTEND_SCOPE; }
    if name == "extend.prevent-once" { return PREVENT_ONCE; }
    if name == "opaque" { return OPAQUE; }
    return 0;
}

// A node and its parent can share one range. Their sizes always differ.
fn capture_node(nodes: const ts::Node[:], capture: const ts::Capture&) -> i64 {
    var i = last_node_before(nodes,capture.start);
    while i >= 0 && nodes[i].start == capture.start {
        if nodes[i].end == capture.end && nodes[i].subtree == capture.subtree { return i; }
        i = nodes[i].parent;
    }
    return -1;
}

fn attach_capture(tree: IndentTree&, capture: const ts::Capture&, anchor: i64) {
    var flag = indent_flag(capture.name);
    if flag == 0 && capture.name != "align" { return; }
    let i = capture_node(tree.nodes,capture);
    if i < 0 { return; }
    if tree.info[i].flags == 0 && tree.info[i].anchor < 0 { tree.changed.push(i); }
    if capture.header && flag < EXTEND_SCOPE {
        if flag == INCREASE || flag == INDENT_ALWAYS { flag |= HEADER_SCOPE; }
        flag |= BODY;
    }
    tree.info[i].flags |= flag;
    if capture.name == "align" && anchor >= 0 { tree.info[i].anchor = anchor; }
}

fn query_indents(tree: IndentTree&, text: const u8[:], first: i64, past: i64, newline: i64) -> bool {
    for idx in tree.changed {
        tree.info[idx].flags = 0;
        tree.info[idx].anchor = -1;
    }
    tree.changed.clear();
    tree.captures.clear();
    let layer = tree.layers[tree.active];
    if !ts::layer_query(layer,tree.spans,text,ts::Kind.Indents,first,past,tree.revision,tree.captures,newline) {
        return false;
    }
    var i = 0;
    while i < tree.captures.len {
        let start = i;
        var anchor = -1;
        while i < tree.captures.len && tree.captures[i].group == tree.captures[start].group {
            if tree.captures[i].name == "anchor" { anchor = tree.captures[i].start; }
            i += 1;
        }
        for j in start..i {
            let item = tree.captures[j];
            attach_capture(tree,item,anchor);
        }
    }
    return true;
}

// Keep the layer map and node table for the duration of one command.
// Dense multi-cursors share the same window and every hybrid baseline
// resolves its own injection layer. No buffer slices escape the command.
fn indent_window_start(text: const u8[:], pos: i64) -> i64 {
    var start = line_start(text,pos);
    var n = 0;
    while start > 0 && n < 4 {
        start = prev_line(text,start);
        let end = line_end(text,start);
        if skip_space(text,start,end) < end { n += 1; }
    }
    return start;
}

fn select_indent_layer(tree: IndentTree&, text: const u8[:], pos: i64) -> bool {
    if !tree.ready { return false; }
    var selected = 0;
    for layer,i in tree.layers {
        if layer_contains(layer,tree.spans,pos) &&
           layer.depth > tree.layers[selected].depth { selected = i; }
    }
    // Same-language macros are accounted for by the host tree, even if a
    // different language is found between the host and the innermost layer.
    if tree.layers[selected].language == ts::active { selected = 0; }
    if selected == tree.active { return true; }
    if selected > 0 {
        let language = tree.layers[selected].language;
        var source: u8[>..] = [];
        if ts::parser_for(language) < 0 || !ts::read_query(syntax::language_name(language),ts::Kind.Indents,source) {
            selected = 0;
        }
    }
    if selected == tree.active { return true; }
    tree.active = -1;
    tree.nodes.clear();
    if !ts::layer_nodes(tree.layers[selected],tree.spans,text,tree.nodes,tree.first,tree.past,tree.revision) {
        return false;
    }
    tree.active = selected;
    tree.info.clear();
    tree.changed.clear();
    for node,i in tree.nodes {
        tree.info.push(IndentNode {});
        if node.parent >= 0 {
            let prior = tree.info[node.parent].last;
            if prior >= 0 { tree.info[prior].next = i; }
            tree.info[node.parent].last = i;
        }
    }
    return true;
}

fn prepare_indent_layers(tree: IndentTree&, text: const u8[:], pos: i64, whole: bool = false) -> bool {
    if ts::active < 0 || text.len == 0 { return false; }
    // The start of the four-line lookbehind never retreats as the
    // requested position increases. Reuse it for later positions in
    // this window, including repeated splits on a very long line.
    if !whole && tree.requested >= 0 && pos >= tree.requested && pos < tree.past {
        return tree.ready;
    }
    let first = if whole { 0 } else { indent_window_start(text,pos) };
    if tree.first < 0 || first < tree.first || pos >= tree.past || (whole && tree.past < text.len) {
        let past = if whole { text.len } else { max(next_line(text,pos),min(text.len,pos+2048)) };
        tree.requested = if whole { 0 } else { pos };
        tree.recent = [IndentMemo {}; 5];
        tree.layers.clear();
        tree.spans.clear();
        tree.active = -1;
        tree.first = first;
        tree.past = past;
        // A known injection with no installed parser still owns its range.
        // It makes Helix fall back to the root, bypassing older injections.
        tree.ready = ts::layers(ts::active,text,first,past,tree.revision,tree.layers,tree.spans,true);
    }
    return tree.ready;
}

fn load_indent_tree(tree: IndentTree&, text: const u8[:], pos: i64, whole: bool = false) -> bool {
    return prepare_indent_layers(tree,text,pos,whole) && select_indent_layer(tree,text,pos);
}

fn indent_line_level(text: const u8[:], pos: i64, tab_width: i64, unit: i64) -> i64 {
    let start = line_start(text,pos);
    var p = start;
    var width = 0;
    while p < text.len {
        if text[p] == '\t' { width += tab_width_at(width,tab_width); }
        else if text[p] == ' ' { width += 1; }
        else { break; }
        p += 1;
    }
    return width / max(1,unit);
}

fn injection_base_level(tree: const IndentTree&, text: const u8[:], pos: i64,
                        tab_width: i64, unit: i64) -> i64 {
    if tree.active == 0 { return 0; }
    let layer = tree.layers[tree.active];
    var start = layer.start;
    var end = layer.end;
    for span in tree.spans[layer.first..layer.past] {
        if span.start <= pos && pos < span.end { start = span.start; end = span.end; break; }
    }
    while start < end && char_is_space(char_at(text,start)) { start = next_char(text,start); }
    return indent_line_level(text,if start < end { start } else { pos },tab_width,unit);
}

// A header-scoped body includes the line starting at its first token. The
// preceding node's immediate next sibling is the only possible candidate.
fn candidate_body(tree: const IndentTree&, prior: i64, pos: i64) -> i64 {
    var n = prior;
    while n >= 0 && tree.nodes[n].end <= pos {
        let next = tree.info[n].next;
        if next >= 0 && tree.nodes[next].start >= pos { return next; }
        n = tree.nodes[n].parent;
    }
    return -1;
}

// The leaf that ends the last child before pos in the node at pos. A token
// that the parser found missing at pos is such a leaf.
fn preceding_leaf(tree: const IndentTree&, node: i64, pos: i64) -> i64 {
    var i = last_node_before(tree.nodes,pos);
    while i > node {
        while tree.nodes[i].parent > node { i = tree.nodes[i].parent; }
        if tree.nodes[i].parent == node && tree.nodes[i].end <= pos { break; }
        i -= 1;
    }
    if i <= node { return -1; }
    while tree.info[i].last >= 0 { i = tree.info[i].last; }
    return i;
}

// Include the preceding leaf for @extend and a following sibling that
// may have a header-scoped body. All enclosing ancestors intersect this span.
fn query_indents_at(tree: IndentTree&, text: const u8[:], pos: i64, newline: bool) -> bool {
    let prior = preceding_leaf(tree,descendant(tree.nodes,pos,pos),pos);
    var first = pos;
    var past = pos+1;
    if prior >= 0 {
        first = max(0,tree.nodes[prior].end-1);
        if newline {
            let body = candidate_body(tree,prior,pos);
            if body >= 0 { past = max(past,tree.nodes[body].end); }
        }
    }
    return query_indents(tree,text,first,past,if newline { pos } else { -1 });
}

// A split can change row predicates only when it crosses a node
// boundary. Inside one leaf on one line, all ancestor starts and ends
// stay on the same side of the break. Exclude both edges, where
// @extend, @outdent or an adjacent node can change the answer.
// Baseline queries are shared only at their exact source byte.
fn split_indentation(tree: IndentTree&, text: const u8[:], line: LineCursor, pos: i64,
                     slot: i64, tab_width: i64, unit: i64) -> Indentation, bool {
    let cached = tree.recent[slot];
    if cached.layer == tree.active && cached.tab == tab_width && cached.unit == unit &&
       cached.first <= pos && pos < cached.past { return cached.indent,true; }

    let newline = slot == 0;
    if !query_indents_at(tree,text,pos,newline) { return Indentation {},false; }
    let value = containment_accounting(tree,text,pos,newline,tab_width,unit,line);
    var first = pos;
    var past = pos+1;
    if newline {
        let i = last_node_before(tree.nodes,pos);
        if i >= 0 && tree.info[i].last < 0 && tree.nodes[i].start < pos && pos < tree.nodes[i].end {
            first = max(line.start,tree.nodes[i].start+1);
            past = min(line.lf+1,tree.nodes[i].end);
        }
    }
    tree.recent[slot] = IndentMemo { layer:tree.active,first:first,past:past,tab:tab_width,
                                     unit:unit,indent:value };
    return value,true;
}

// These standalone checks use the document language's query. Unlike
// indentation itself, an embedded grammar cannot supply its own captures.
fn is_outdent_token_at(text: const u8[:], pos: i64, revision: i64 = -1) -> bool {
    var tree = IndentTree { revision: revision, .. };
    if !load_indent_tree(tree,text,pos) || tree.layers[tree.active].language != ts::active { return false; }
    if !query_indents(tree,text,pos,pos+1,-1) { return false; }
    return indent_scope_flags(tree,pos,DECREASE | OUTDENT_ALWAYS);
}

fn is_opaque_interior(text: const u8[:], pos: i64, revision: i64 = -1) -> bool {
    var tree = IndentTree { revision: revision, .. };
    if !load_indent_tree(tree,text,pos) || tree.layers[tree.active].language != ts::active { return false; }
    if !query_indents(tree,text,pos,pos+1,-1) { return false; }
    let start = line_start(text,pos);
    for &capture in tree.captures {
        if capture.name == "opaque" && capture.start < start && pos < capture.end { return true; }
    }
    return false;
}

fn indent_start_node(tree: const IndentTree&, text: const u8[:], pos: i64, start: i64, newline: bool,
                     tab_width: i64, unit: i64) -> i64 {
    let node = descendant(tree.nodes,pos,pos);
    let prior = preceding_leaf(tree,node,pos);
    if prior < 0 { return node; }
    if newline {
        let body = candidate_body(tree,prior,pos);
        if body >= 0 && (tree.info[body].flags & BODY) != 0 { return body; }
    }
    var i = prior;
    var prevent = false;
    while i >= 0 && i != node {
        let flags = tree.info[i].flags;
        if (flags & PREVENT_ONCE) != 0 { prevent = true; }
        if (flags & EXTEND_SCOPE) != 0 {
            if prevent { prevent = false; }
            else if tree.nodes[i].end >= start || indent_line_level(text,pos,tab_width,unit) >
                       indent_line_level(text,tree.nodes[i].start,tab_width,unit) { return i; }
        }
        i = tree.nodes[i].parent;
    }
    return node;
}

fn indent_scope_flags(tree: const IndentTree&, pos: i64, flag: i64) -> bool {
    var i = descendant(tree.nodes,pos,pos);
    while i >= 0 && tree.nodes[i].start == pos {
        if (tree.info[i].flags & flag) != 0 { return true; }
        i = tree.nodes[i].parent;
    }
    return false;
}

// Compare byte boundaries to the beginning of the target line. For a
// hypothetical split, a node starting at the split moves to the next line
// while an exclusive end there stays on the previous line.
fn containment_accounting(tree: const IndentTree&, text: const u8[:], pos: i64, newline: bool,
                          tab_width: i64, unit: i64, line: LineCursor = LineCursor {}) -> Indentation {
    let start = if line.lf < 0 { line_start(text,pos) } else { line.start };
    let end = if line.lf < 0 { next_line(text,start) } else { min(line.lf+1,text.len) };
    var node = indent_start_node(tree,text,pos,start,newline,tab_width,unit);
    let at = if newline { pos } else { start };
    var levels = 0;
    var outdent = 0;
    var anchor = -1;
    var counted = -1;
    while node >= 0 {
        let item = tree.nodes[node];
        let info = tree.info[node];
        let flags = info.flags;
        node = item.parent;
        if flags == 0 && info.anchor < 0 { continue; }
        if (flags & OPAQUE) != 0 && item.start < start && pos < item.end {
            // An all-whitespace line contributes its full RopeSlice,
            // including the terminator. Keep the start explicitly because
            // the alignment may end at the beginning of the next line.
            return Indentation { anchor:skip_space(text,start,end),prefix_start:start, .. };
        }
        let header = (flags & HEADER_SCOPE) != 0 && item.parent >= 0;
        let begin = if header { tree.nodes[item.parent].start } else { item.start };
        let within = begin < at && (item.end > at || (!newline && item.end == at));
        let opens_here = item.start >= at && item.start < end;
        let increases = (flags & (INCREASE | INDENT_ALWAYS)) != 0;
        let decreases = (flags & (DECREASE | OUTDENT_ALWAYS)) != 0;
        if increases != decreases {
            if within && (flags & INCREASE) != 0 {
                let row = if begin >= start { start } else { line_start(text,begin) };
                if row != counted { levels += 1; counted = row; }
            }
            if within && (flags & INDENT_ALWAYS) != 0 { levels += 1; }
            if opens_here && (flags & DECREASE) != 0 { outdent += 1; }
            if opens_here && (flags & OUTDENT_ALWAYS) != 0 { outdent += 1; }
        }
        if within && anchor < 0 && info.anchor >= 0 { anchor = info.anchor; }
    }
    if anchor >= 0 { levels = 0; }
    levels += injection_base_level(tree,text,pos,tab_width,unit);
    return Indentation { levels:levels - outdent,anchor:anchor, .. };
}

fn alignment_prefix(text: const u8[:], indent: Indentation) -> const u8[:] {
    if indent.anchor < 0 { return text[..0]; }
    if indent.prefix_start >= 0 { return text[indent.prefix_start..indent.anchor]; }
    return text[line_start(text,indent.anchor)..indent.anchor];
}

fn whitespace_with_same_width(text: const u8[:], out: u8[>..]&) {
    var p = 0;
    while p < text.len {
        let next = next_grapheme(text,p,true);
        if text[p] == '\t' { out.push('\t'); }
        else {
            let width = grapheme_width(text,p,0,1,next);
            for _ in width { out.push(' '); }
        }
        p = next;
    }
}
