// Port of Tree-sitter's reusable_node.h, see LICENSE-tree-sitter. This walks
// the previous syntax tree in step with the parser, which takes over whole
// subtrees from it where the source has not changed.
namespace sitter;

import tree_sitter.length;
import tree_sitter.subtree;

struct ReusableEntry { tree: u64, child_index: i64, byte_offset: u32 }

struct ReusableNode {
    last_external_token: u64 = 0,
    stack: ReusableEntry[>..<] = [],
}

fn clear_reusable(r: ReusableNode&) {
    r.stack.clear();
    r.last_external_token = 0;
}

fn reusable_tree(r: const ReusableNode&) -> u64 {
    if r.stack.len == 0 { 0 } else { r.stack[r.stack.len-1].tree }
}

fn reusable_offset(r: const ReusableNode&) -> u32 {
    if r.stack.len == 0 { MAX_BYTE } else { r.stack[r.stack.len-1].byte_offset }
}

fn reusable_advance(r: ReusableNode&, f: const Forest&) {
    let last = r.stack[r.stack.len-1];
    let offset = last.byte_offset+subtree_total_bytes(f, last.tree);
    if has(f, last.tree, EXTERNAL_TOKENS) { r.last_external_token = last_external_token(f, last.tree); }
    loop {
        let next = r.stack.pop().child_index+1;
        if r.stack.len == 0 { return; }
        let tree = r.stack[r.stack.len-1].tree;
        if next < subtree_child_count(f, tree) {
            r.stack.push(ReusableEntry { tree: subtree_child(f, tree, next), child_index: next, byte_offset: offset });
            return;
        }
    }
}

fn reusable_descend(r: ReusableNode&, f: const Forest&) -> bool {
    let last = r.stack[r.stack.len-1];
    if subtree_child_count(f, last.tree) == 0 { return false; }
    r.stack.push(ReusableEntry { tree: subtree_child(f, last.tree, 0), child_index: 0, byte_offset: last.byte_offset });
    true
}

fn reusable_advance_past_leaf(r: ReusableNode&, f: const Forest&) {
    while reusable_descend(r, f) {}
    reusable_advance(r, f);
}

// The root is never reused. Accepting it added the end of the file and the
// extras around it, so its structure is not that of a normal reduction.
fn reset_reusable(r: ReusableNode&, f: const Forest&, root: u64) {
    clear_reusable(r);
    r.stack.push(ReusableEntry { tree: root, child_index: 0, byte_offset: 0 });
    if !reusable_descend(r, f) { clear_reusable(r); }
}
