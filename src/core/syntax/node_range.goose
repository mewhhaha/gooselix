// Tree-sitter reports nodes in preorder. Both the indentation queries and
// structural editing keep these coordinates, with different node payloads.
namespace hx;

import std;

fn last_node_before<T>(nodes: const T[:], pos: i64) -> i64 {
    var a = 0;
    var b = nodes.len;
    while a < b {
        let mid = (a + b) / 2;
        if nodes[mid].start <= pos { a = mid + 1; }
        else { b = mid; }
    }
    return a - 1;
}

// descendant_for_byte_range(pos, pos) can land on a zero-width node before
// the token starting at pos. Replay just the children beginning at that byte
// in source order. A nonempty ancestor ending there excludes its subtree.
fn point_candidate<T>(nodes: const T[:], pos: i64) -> i64 {
    let last = last_node_before(nodes, pos);
    if last < 1 || nodes[last].start != pos { return last; }
    var first = last;
    while first > 1 && nodes[first-1].start == pos { first -= 1; }
    var node = first-1;
    while node > 0 && nodes[node].end <= pos { node = nodes[node].parent; }
    for i in first..last+1 {
        let n .= nodes[i];
        if n.parent == node && !n.after_empty && (n.end > pos || n.empty_at_point) { node = i; }
    }
    return node;
}

// A tree cursor's goto_first_child_for_byte skips empty children. Direct
// descendant queries use the first matching child, including empty ones.
fn descendant<T>(nodes: const T[:], first: i64, past: i64, named: bool = false,
                 cursor: bool = false) -> i64 {
    let point = first == past && !cursor;
    var node = if point { point_candidate(nodes, first) } else { last_node_before(nodes, first) };
    while node > 0 {
        let n .= nodes[node];
        if n.end >= past && (n.end > first || (point && n.start == first)) &&
           (!named || n.named) { return node; }
        node = n.parent;
    }
    return 0;
}
