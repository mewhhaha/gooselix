// A source-ordered copy of a parsed syntax tree. Coordinates are byte gaps,
// including the exclusive end of every node. Anonymous tokens remain visible
// to sibling and delimiter movements.
namespace hx;

import std;
import core.syntax.node_range;
import core.chars;
import core.match_brackets;
import core.syntax.tree_sitter;

struct SyntaxNode {
    start: i64,
    end: i64,
    parent: i64 = -1,
    prev: i64 = -1,
    next: i64 = -1,
    first: i64 = -1,
    last: i64 = -1,
    named: bool = true,
    open: i64 = -1,
    close: i64 = -1,
    empty_at_point: bool = false,
    after_empty: bool = false,
    has_children: bool = false,
    error: bool = false,
    open_at: i64 = -1,
}

fn add_node(nodes: SyntaxNode[>..]&, parent: i64, a: i64, b: i64) -> i64 {
    let idx = nodes.len;
    let prev = if parent >= 0 { nodes[parent].last } else { -1 };
    nodes.push(SyntaxNode { start: a, end: b, parent: parent, prev: prev, .. });
    if prev >= 0 { nodes[prev].next = idx; }
    else if parent >= 0 { nodes[parent].first = idx; }
    if parent >= 0 { nodes[parent].last = idx; }
    return idx;
}

fn covering_node(nodes: const SyntaxNode[:], a: i64, b: i64, named: bool) -> i64 {
    descendant(nodes,a,b,named,!named)
}

// Keep the grammar's preorder traversal with its anonymous children. Parent
// indices must refer to previously emitted nodes.
fn native_tree(text: const u8[:], source: const ts::Node[:], nodes: SyntaxNode[>..]&) -> bool {
    if source.len == 0 { return false; }
    for entry,i in source {
        if entry.start < 0 || entry.end > text.len || entry.start > entry.end ||
           (i > 0 && (entry.parent < 0 || entry.parent >= i)) { return false; }
        let idx = add_node(nodes,if i == 0 { -1 } else { entry.parent },entry.start,entry.end);
        nodes[idx].named = entry.named;
        nodes[idx].empty_at_point = entry.empty_at_point;
        nodes[idx].after_empty = entry.after_empty;
        nodes[idx].has_children = entry.has_children;
        nodes[idx].error = entry.kind == "ERROR";
    }
    for &item in nodes {
        if !item.named || item.first == item.last { continue; }
        let a = nodes[item.first];
        let b = nodes[item.last];
        if a.start == b.start ||
           next_char(text,a.start) != a.end || next_char(text,b.start) != b.end { continue; }
        let ch = char_at(text,a.start);
        let open,close = get_pair(ch);
        if is_open_pair(ch) && char_at(text,b.start) == close {
            item.open = open;
            item.open_at = a.start;
            item.close = b.start;
        }
    }
    return true;
}
