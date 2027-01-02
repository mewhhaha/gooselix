// Port of Tree-sitter's node.c, see LICENSE-tree-sitter. A node is a value
// that refers to a subtree and knows its position, which subtrees do not.
namespace sitter;

import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.subtree;
import tree_sitter.tree;

struct Node {
    // The slot of the subtree in the forest identifies the node. Zero is
    // the null node.
    id: u32 = 0,
    root: u32 = 0,          // id of the tree's root
    subtree: u64 = 0,
    position: Length = Length {},
    alias: u32 = 0,
}

fn root_node(f: const Forest&, t: const Tree&) -> Node {
    let root = tree_root(f, t);
    if root == 0 { return Node {}; }
    let id = t.root as! u32;
    Node { id: id, root: id, subtree: root, position: subtree_padding(f, root), alias: 0 }
}

fn is_null(n: Node) -> bool { n.id == 0 }

fn node_start(n: Node) -> i64 { n.position.bytes }
fn node_end(f: const Forest&, n: Node) -> i64 { n.position.bytes+subtree_size(f, n.subtree).bytes }
fn node_end_position(f: const Forest&, n: Node) -> Length { length_add(n.position, subtree_size(f, n.subtree)) }

// The symbol in the grammar's own numbering, or the alias.
fn node_own_symbol(f: const Forest&, n: Node) -> i64 {
    if n.alias != 0 { n.alias } else { subtree_symbol(f, n.subtree) }
}
fn node_symbol(f: const Forest&, lang: const language::Language&, n: Node) -> i64 {
    language::public_symbol(lang, node_own_symbol(f, n))
}
fn node_type(f: const Forest&, lang: const language::Language&, n: Node) -> const u8[:] {
    language::symbol_name(lang, node_own_symbol(f, n))
}

fn node_is_named(f: const Forest&, lang: const language::Language&, n: Node) -> bool {
    if n.alias != 0 { return language::symbol_metadata(lang, n.alias) & language::NAMED != 0; }
    has(f, n.subtree, NAMED)
}
fn node_is_extra(f: const Forest&, n: Node) -> bool { has(f, n.subtree, EXTRA) }
fn node_is_missing(f: const Forest&, n: Node) -> bool { has(f, n.subtree, MISSING) }
fn node_has_changes(f: const Forest&, n: Node) -> bool { has(f, n.subtree, HAS_CHANGES) }
fn node_has_error(f: const Forest&, n: Node) -> bool { subtree_error_cost(f, n.subtree) > 0 }
fn node_is_error(f: const Forest&, n: Node) -> bool { node_own_symbol(f, n) == language::ERROR }
fn node_parse_state(f: const Forest&, n: Node) -> i64 { subtree_parse_state(f, n.subtree) }
fn node_descendant_count(f: const Forest&, n: Node) -> i64 {
    subtree_visible_descendant_count(f, n.subtree) as i64+1
}

fn node_child_count(f: const Forest&, n: Node) -> i64 { subtree_visible_child_count(f, n.subtree) }
fn node_named_child_count(f: const Forest&, n: Node) -> i64 {
    if is_inline(n.subtree) { 0 } else { f.nodes[n.subtree >> 1].named_child_count }
}

// ---- children ------------------------------------------------------------

// Walks all children, hidden ones as well. `position` is the end of the
// child returned last.
struct ChildIterator {
    parent: u64,
    root: u32,
    position: Length,
    production_id: i64,
    index: i64 = 0,
    structural_index: i64 = 0,
}

fn iterate_children(f: const Forest&, n: Node) -> ChildIterator {
    ChildIterator {
        parent: n.subtree, root: n.root, position: n.position,
        production_id: subtree_production_id(f, n.subtree), ..
    }
}

fn next_child(f: const Forest&, lang: const language::Language&, it: ChildIterator&) -> Node {
    if it.index >= subtree_child_count(f, it.parent) { return Node {}; }
    let slot = f.nodes[it.parent >> 1].children+it.index;
    let child = f.slots[slot];
    var alias = 0;
    if !has(f, child, EXTRA) {
        alias = language::alias_at(lang, it.production_id, it.structural_index);
        it.structural_index += 1;
    }
    if it.index > 0 { it.position = length_add(it.position, subtree_padding(f, child)); }
    let n = Node { id: slot as! u32, root: it.root, subtree: child, position: it.position, alias: alias as! u32 };
    it.position = length_add(it.position, subtree_size(f, child));
    it.index += 1;
    n
}

// Hidden nodes are skipped, and so are anonymous ones if only named nodes
// are asked for.
fn is_relevant(f: const Forest&, lang: const language::Language&, n: Node, anonymous: bool) -> bool {
    if anonymous { return n.alias != 0 || has(f, n.subtree, VISIBLE); }
    if n.alias != 0 { return node_is_named(f, lang, n); }
    subtree_flags(f, n.subtree) & (VISIBLE|NAMED) == VISIBLE|NAMED
}

fn relevant_child_count(f: const Forest&, n: Node, anonymous: bool) -> i64 {
    if anonymous { node_child_count(f, n) } else { node_named_child_count(f, n) }
}

fn node_child(f: const Forest&, lang: const language::Language&, n: Node, index: i64,
              anonymous: bool = true) -> Node {
    var parent = n;
    var left = index;
    loop {
        var it = iterate_children(f, parent);
        var descended = false;
        loop {
            let child = next_child(f, lang, it);
            if is_null(child) { break; }
            if is_relevant(f, lang, child, anonymous) {
                if left == 0 { return child; }
                left -= 1;
                continue;
            }
            let count = relevant_child_count(f, child, anonymous);
            if left < count {
                parent = child;
                descended = true;
                break;
            }
            left -= count;
        }
        if !descended { return Node {}; }
    }
}

// The visible child that contains a descendant, or null for the descendant
// of another node.
recursive fn child_with_descendant(f: const Forest&, lang: const language::Language&, n: Node,
                                   descendant: Node) -> Node {
    let start = node_start(descendant);
    let end = node_end(f, descendant);
    let empty = start == end;
    var parent = n;
    loop {
        var it = iterate_children(f, parent);
        var child = Node {};
        loop {
            child = next_child(f, lang, it);
            if is_null(child) || node_start(child) > start { return Node {}; }
            if child.id == descendant.id { return child; }
            let past: i64 = it.position.bytes;
            // Whether an empty node belongs to this child or to a later one
            // can only be found out by looking.
            if empty && past >= end && node_child_count(f, child) > 0 {
                let found = child_with_descendant(f, lang, child, descendant);
                if !is_null(found) { return if is_relevant(f, lang, child, true) { child } else { found }; }
            }
            let before = if empty { past <= end } else { past < end };
            if !before && node_child_count(f, child) > 0 { break; }
        }
        if is_relevant(f, lang, child, true) { return child; }
        parent = child;
    }
}

fn node_parent(f: const Forest&, lang: const language::Language&, n: Node) -> Node {
    if n.id == n.root { return Node {}; }
    let root = f.slots[n.root];
    var node = Node { id: n.root, root: n.root, subtree: root, position: subtree_padding(f, root), alias: 0 };
    loop {
        let next = child_with_descendant(f, lang, node, n);
        if is_null(next) || next.id == n.id { return node; }
        node = next;
    }
}

// ---- siblings ------------------------------------------------------------

recursive fn has_trailing_empty_descendant(f: const Forest&, t: u64, other: u64) -> bool {
    var i = subtree_child_count(f, t);
    while i > 0 {
        i -= 1;
        let child = subtree_child(f, t, i);
        if subtree_total_bytes(f, child) > 0 { return false; }
        if child == other || has_trailing_empty_descendant(f, child, other) { return true; }
    }
    false
}

fn node_prev_sibling(f: const Forest&, lang: const language::Language&, n: Node, anonymous: bool = true) -> Node {
    let empty = subtree_total_bytes(f, n.subtree) == 0;
    let target_end = node_end(f, n);
    var node = node_parent(f, lang, n);
    var earlier = Node {};
    var earlier_is_relevant = false;
    while !is_null(node) {
        var before = Node {};
        var before_is_relevant = false;
        var containing = Node {};
        var it = iterate_children(f, node);
        loop {
            let child = next_child(f, lang, it);
            if is_null(child) || child.id == n.id { break; }
            let end: i64 = it.position.bytes;
            if end > target_end ||
               (end == target_end && (!empty || has_trailing_empty_descendant(f, child.subtree, n.subtree))) {
                containing = child;
                break;
            }
            if is_relevant(f, lang, child, anonymous) {
                before = child;
                before_is_relevant = true;
            } else if relevant_child_count(f, child, anonymous) > 0 {
                before = child;
                before_is_relevant = false;
            }
        }
        if !is_null(containing) {
            if !is_null(before) {
                earlier = before;
                earlier_is_relevant = before_is_relevant;
            }
            node = containing;
        } else if before_is_relevant { return before; }
        else if !is_null(before) { node = before; }
        else if earlier_is_relevant { return earlier; }
        else {
            node = earlier;
            earlier = Node {};
            earlier_is_relevant = false;
        }
    }
    Node {}
}

fn node_next_sibling(f: const Forest&, lang: const language::Language&, n: Node, anonymous: bool = true) -> Node {
    let start = node_start(n);
    let target_end = node_end(f, n);
    var node = node_parent(f, lang, n);
    var later = Node {};
    var later_is_relevant = false;
    while !is_null(node) {
        var after = Node {};
        var after_is_relevant = false;
        var containing = Node {};
        var it = iterate_children(f, node);
        loop {
            let child = next_child(f, lang, it);
            if is_null(child) { break; }
            if it.position.bytes <= target_end { continue; }
            let child_start = node_start(child);
            let contains = if start == target_end { child_start < start } else { child_start <= start };
            if contains {
                if child.subtree != n.subtree { containing = child; }
            } else if is_relevant(f, lang, child, anonymous) {
                after = child;
                after_is_relevant = true;
                break;
            } else if relevant_child_count(f, child, anonymous) > 0 {
                after = child;
                break;
            }
        }
        if !is_null(containing) {
            if !is_null(after) {
                later = after;
                later_is_relevant = after_is_relevant;
            }
            node = containing;
        } else if after_is_relevant { return after; }
        else if !is_null(after) { node = after; }
        else if later_is_relevant { return later; }
        else {
            // C does not forget this node, and would come back to it for
            // ever if it had no relevant child. It always has one.
            node = later;
        }
    }
    Node {}
}

// ---- lookup by position --------------------------------------------------

fn node_first_child_for_byte(f: const Forest&, lang: const language::Language&, n: Node, goal: i64,
                             anonymous: bool = true) -> Node {
    var it = iterate_children(f, n);
    var last = it;
    var has_last = false;
    loop {
        let child = next_child(f, lang, it);
        if is_null(child) {
            if !has_last { return Node {}; }
            it = last;
            has_last = false;
            continue;
        }
        if node_end(f, child) <= goal { continue; }
        if is_relevant(f, lang, child, anonymous) { return child; }
        if node_child_count(f, child) == 0 { continue; }
        // Come back for the next sibling if this child has nothing to
        // offer. The comparison with its own child count is C's.
        if it.index < subtree_child_count(f, child.subtree) {
            last = it;
            has_last = true;
        }
        it = iterate_children(f, child);
    }
}

// Follow the children that G(child, end) selects: a negative result means
// that the range lies further on, zero that it lies here, and a positive
// one that no child has it.
fn deepest<G>(f: const Forest&, lang: const language::Language&, n: Node, anonymous: bool) -> Node {
    var last = n;
    var it = iterate_children(f, n);
    loop {
        let child = next_child(f, lang, it);
        if is_null(child) { return last; }
        let order = G(child, it.position);
        if order < 0 { continue; }
        if order > 0 { return last; }
        if is_relevant(f, lang, child, anonymous) { last = child; }
        it = iterate_children(f, child);
    }
}

fn node_descendant_for_byte_range(f: const Forest&, lang: const language::Language&, n: Node, start: i64, end: i64,
                                  anonymous: bool = true) -> Node {
    if start > end { return Node {}; }
    deepest(f, lang, n, anonymous) { child, position =>
        let past: i64 = position.bytes;
        let empty = node_start(child) == past;
        if past < end || (if empty { past < start } else { past <= start }) { -1 }
        else if start < node_start(child) { 1 } else { 0 }
    }
}

fn node_descendant_for_point_range(f: const Forest&, lang: const language::Language&, n: Node, start: Point, end: Point,
                                   anonymous: bool = true) -> Node {
    if point_lt(end, start) { return Node {}; }
    deepest(f, lang, n, anonymous) { child, position =>
        let past = extent(position);
        let first = extent(child.position);
        if point_lt(past, end) || (if first == past { point_lt(past, start) } else { point_lte(past, start) }) { -1 }
        else if point_lt(start, first) { 1 } else { 0 }
    }
}

// ---- fields --------------------------------------------------------------

recursive fn node_child_by_field_id(f: const Forest&, lang: const language::Language&, n: Node, field: i64) -> Node {
    var node = n;
    loop {
        if field == 0 || node_child_count(f, node) == 0 { return Node {}; }
        // The entries are sorted by field.
        var entries = language::field_map(lang, subtree_production_id(f, node.subtree));
        while entries.len > 0 && language::entry_field(entries[0]) < field { entries = entries[1..]; }
        while entries.len > 0 && language::entry_field(entries[entries.len-1]) > field {
            entries = entries[..entries.len-1];
        }
        if entries.len == 0 { return Node {}; }

        var it = iterate_children(f, node);
        var inherited = Node {};
        loop {
            let child = next_child(f, lang, it);
            if is_null(child) { return child; }
            if has(f, child.subtree, EXTRA) || it.structural_index-1 < language::entry_child(entries[0]) { continue; }
            // A visible parent has the fields of its hidden children.
            if language::entry_inherited(entries[0]) {
                if entries.len == 1 {
                    inherited = child;
                    break;
                }
                let found = node_child_by_field_id(f, lang, child, field);
                if !is_null(found) { return found; }
            } else if is_relevant(f, lang, child, true) { return child; }
            else if node_child_count(f, child) > 0 { return node_child(f, lang, child, 0); }
            entries = entries[1..];
            if entries.len == 0 { return Node {}; }
        }
        node = inherited;
    }
}

fn direct_field(lang: const language::Language&, production: i64, structural_index: i64) -> i64 {
    for entry in language::field_map(lang, production) {
        if !language::entry_inherited(entry) && language::entry_child(entry) == structural_index {
            return language::entry_field(entry);
        }
    }
    0
}

// The field of a visible child, or zero. A hidden parent's own field holds
// for its children that have none.
fn node_field_for_child(f: const Forest&, lang: const language::Language&, n: Node, index: i64,
                        anonymous: bool = true) -> i64 {
    var it = iterate_children(f, n);
    var left = index;
    var inherited = 0;
    loop {
        let child = next_child(f, lang, it);
        if is_null(child) { return 0; }
        let relevant = is_relevant(f, lang, child, anonymous);
        let count = if relevant { 1 } else { relevant_child_count(f, child, anonymous) };
        if left >= count {
            left -= count;
            continue;
        }
        if relevant && node_is_extra(f, child) { return 0; }
        let field = direct_field(lang, it.production_id, it.structural_index-1);
        if field != 0 { inherited = field; }
        if relevant { return inherited; }
        it = iterate_children(f, child);
    }
}
