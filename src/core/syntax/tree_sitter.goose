// Syntax and textobject API. The active language belongs to the command
// target. Rendering other documents always passes an explicit language.
namespace ts;
import std;
import core.syntax;
import platform.linux;
import core.syntax.query_result;
import core.syntax.transport;
import core.syntax.layers;

var active: i64 = -1;
var tree_nodes: Node[>..] = [];
var query_captures: Capture[>..] = [];

fn activate(language: const u8[:]) {
    active = syntax::language_id(language);
}

// Position queries for indentation only need a small part of a large
// tree. Include ancestors, the last preceding leaf and following siblings.
fn layer_nodes(layer: Layer, spans: const Span[:], text: const u8[:], out: Node[>..]&,
               first: i64 = 0, past: i64 = -1, revision: i64 = -1, branch_limit: i64 = -1) -> bool {
    var a = max(first,layer.start);
    let b = if past < 0 { layer.end } else { min(past,layer.end) };
    if b < a || layer.end > text.len || layer.start < 0 { return false; }
    var step = 2;
    loop {
        if !request_ranges(layer.language,text[layer.start..layer.end],"nodes",a-layer.start,b-layer.start,
                           if layer.parent < 0 { revision } else { -1 },
                           layer_ranges(layer,spans),layer.start,layer.id,branch_limit,
                           layer.parent >= 0,layer.origin) || !decode_nodes(layer,out) { return false; }
        if branch_limit >= 0 || a == layer.start || !legacy_node_seek { return true; }
        // Versions 2 and 3 jumped to the last child when a byte seek
        // landed in an invisible terminator. A missing predecessor at the
        // left edge calls for an earlier seek on the same parsed tree.
        var i = 0;
        while i < out.len && out[i].start < a { i += 1; }
        if i == 0 || i == out.len || out[i].parent != i-1 { return true; }
        a = max(layer.start,a-step);
        step *= 2;
        out.clear();
    }
}

// A compact wire record expands into a node with inline kind and
// field names. Check the decoded array against this build's reserve.
fn node_limit() -> i64 {
    let exemplar = [Node { .. }];
    min(300000,unix::document_limit()/bytes_of(exemplar).len)
}

fn decode_nodes(layer: Layer, out: Node[>..]&) -> bool {
    var r = Read {};
    let limit = node_limit();
    while r.at < reply.len {
        var node = Node { start: layer.start + number(r), end: layer.start + number(r),
                          parent: number(r)-1, named: false, .. };
        let flags = number(r);
        node.named = (flags & 1) != 0;
        node.child_for_byte = (flags & 2) != 0;
        node.empty_at_point = (flags & 4) != 0;
        node.after_empty = (flags & 8) != 0;
        node.has_children = (flags & 16) != 0;
        let kind = bytes(r);
        let field = bytes(r);
        if r.failed || node.end > layer.end || node.start > node.end || node.parent >= out.len ||
           out.len >= limit || (node.parent < 0 && out.len > 0) {
            out.clear();
            return false;
        }
        node.kind.append(kind[..min(kind.len,node.kind.cap)]);
        node.field.append(field[..min(field.len,node.field.cap)]);
        out.push(node);
    }
    out.len > 0
}

// Include immediate siblings of every node containing at. The first
// and last child are always visible. A zero limit includes all siblings.
fn layer_branch(layer: Layer, spans: const Span[:], text: const u8[:], out: Node[>..]&,
                at: i64, revision: i64 = -1, limit: i64 = 64) -> bool {
    if at < layer.start || at > layer.end || limit < 0 { return false; }
    layer_nodes(layer,spans,text,out,at,at,revision,limit)
}

// Replace an opaque content leaf (e.g. HTML raw_text) with its embedded
// syntax tree. The outer parent and field stay intact. Retain the host's
// structural nodes for overlapping injections such as a template literal.
fn merge_tree(layer: Layer, host: Node[>..]&, child: const Node[:]) {
    var at = -1;
    for &node,i in host {
        if node.start > layer.start { break; }
        if node.start == layer.start && node.end == layer.end &&
           (i+1 == host.len || host[i+1].parent != i) { at = i; break; }
    }
    if at < 0 || child.len == 0 || host.len + child.len > node_limit() { return; }
    let old = host[at];
    let len = host.len;
    for _ in 1..child.len { host.push(old); }
    for n in len-at-1 {
        let i = len - 1 - n;
        var item = host[i];
        if item.parent > at { item.parent += child.len-1; }
        host[i+child.len-1] = item;
    }
    for c,i in child {
        host[at+i] = c;
        if i == 0 { host[at].parent = old.parent; host[at].field = old.field; }
        else { host[at+i].parent += at; }
    }
}

fn nodes(text: const u8[:]) -> const Node[:] {
    tree_nodes.clear();
    var stack: Layer[>..] = [];
    var spans: Span[>..] = [];
    if layers(active,text,0,text.len,-1,stack,spans) && layer_nodes(stack[0],spans,text,tree_nodes) {
        var child: Node[>..] = [];
        for i in 1..stack.len {
            child.clear();
            if layer_nodes(stack[i],spans,text,child) { merge_tree(stack[i],tree_nodes,child); }
        }
    }
    tree_nodes[..]
}

fn captures(text: const u8[:], kind: const u8[:]) -> const Capture[:] {
    query_captures.clear();
    let _ = query_ranges(active,text,kind,0,text.len,query_captures,-1,no_ranges,0);
    query_captures[..]
}

fn objects(text: const u8[:]) -> const Capture[:] {
    query_captures.clear();
    var stack: Layer[>..] = [];
    var spans: Span[>..] = [];
    if layers(active,text,0,text.len,-1,stack,spans) {
        for layer in stack {
            let at = query_captures.len;
            let base = if at > 0 { query_captures[at-1].group + 1 } else { 0 };
            if layer_query(layer,spans,text,"textobjects",0,text.len,-1,query_captures) {
                for j in at..query_captures.len { query_captures[j].group += base; }
            }
        }
    }
    query_captures[..]
}
