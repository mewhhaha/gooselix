// Port of the tree-house TreeCursor traversal used by helix-core. Each
// injection retains a distinct syntax tree. A descent can enter the child
// tree, while ascending out of an injection reaches its parent layer root.
namespace hx;

import std;
import core.structure;
import core.syntax.layers;
import core.syntax.textobject_cache;
import core.syntax.tree_sitter;

struct CursorEntry {
    layer: i64,
    at: i64,
    complete: bool,
    first: i64,
    past: i64,
}

var cursor_serial = -1;
var cursor_entries: CursorEntry[>..] = [];
var cursor_nodes: SyntaxNode[>..] = [];

fn clear_cursor_cache() {
    cursor_entries.clear();
    cursor_nodes.clear();
    cursor_serial = object_serial;
}

// Node indices remain relative to each view. Small trees can be reused by
// every cursor in a document. On large files ask for only the path to the
// cursor with siblings for matching, or all siblings for select-all.
fn cursor_tree(text: const u8[:], layer: i64&, pos: i64, all: bool = false) -> const SyntaxNode[:] {
    if cursor_serial != object_serial { clear_cursor_cache(); }
    var raw: ts::Node[>..] = [];
    var tree: SyntaxNode[>..] = [];
    while true {
        let branch = layer >= 0 && object_layers[layer].end-object_layers[layer].start > 65536;
        let at = if branch { pos } else { -1 };
        for saved in cursor_entries {
            if saved.layer == layer && saved.at == at && (!all || saved.complete) {
                return cursor_nodes[saved.first..saved.past];
            }
        }
        if layer >= 0 {
            let item = object_layers[layer];
            raw.clear();
            let ok = if branch {
                ts::layer_branch(item,object_spans,text,raw,pos,object_revision,if all { 0 } else { 64 })
            } else { ts::layer_nodes(item,object_spans,text,raw,0,-1,object_revision) };
            if !ok || !native_tree(text,raw,tree,true) {
                tree.clear();
                layer = item.parent;
                continue;
            }
        } else { syntax_tree(text,tree); }
        if cursor_entries.len >= 64 || cursor_nodes.len+tree.len > 65536 { clear_cursor_cache(); }
        let first = cursor_nodes.len;
        cursor_nodes.append(tree);
        cursor_entries.push(CursorEntry { layer:layer,at:at,complete:!branch || all,
                                           first:first,past:cursor_nodes.len });
        return cursor_nodes[first..];
    }
    return cursor_nodes[..0];
}

fn cursor_parent_layer(layer: i64) -> i64 {
    if layer <= 0 { return -1; }
    return object_layers[layer].parent;
}

// For trivia gaps, walking to the first child at a byte is observably
// different from picking the next visible sibling. A grammar can consume
// the byte in an invisible subtree with no child to descend into.
fn cursor_can_descend(text: const u8[:], layer: i64, pos: i64, parent: SyntaxNode) -> bool {
    if layer < 0 { return true; }
    var raw: ts::Node[>..] = [];
    if !ts::layer_branch(object_layers[layer],object_spans,text,raw,pos,object_revision,1) { return true; }
    var i = raw.len;
    while i > 0 {
        i -= 1;
        if raw[i].start == parent.start && raw[i].end == parent.end { return raw[i].child_for_byte; }
    }
    return true;
}

// goto_first_child enters an injection only when the injection covers
// the whole host node. It treats the exclusive end as part of this test.
fn cursor_child_layer(layer: i64, node: SyntaxNode) -> i64 {
    if layer < 0 { return -1; }
    for item,i in object_layers {
        if item.parent != layer || !in_object_span(item,node.start) { continue; }
        for span in object_spans[item.first..item.past] {
            if span.start <= node.start && span.end >= node.end { return i; }
        }
    }
    return -1;
}
