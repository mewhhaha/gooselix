// Port of Tree-sitter's tree.c, see LICENSE-tree-sitter.
namespace sitter;

import tree_sitter.length;
import tree_sitter.subtree;

// A syntax tree in a Forest. The root has a slot like any child. Trees that
// come from edits of one source share their unchanged subtrees.
struct Tree { root: i64 = 0, ranges: Range[>..] = [] }

fn tree_root(f: const Forest&, t: const Tree&) -> u64 { if t.root == 0 { 0 } else { f.slots[t.root] } }

// Takes over the reference to `root`.
fn set_tree_root(f: Forest&, t: Tree&, root: u64) {
    if t.root == 0 { t.root = store_run(f, [root]); } else { f.slots[t.root] = root; }
}

fn delete_tree(f: Forest&, t: Tree&) {
    if t.root == 0 { return; }
    release(f, f.slots[t.root]);
    free_slots(f, t.root, 1);
    t.root = 0;
    t.ranges.clear();
    if f.live == 0 { clear_forest(f); }
}

fn copy_tree(f: Forest&, from: const Tree&, to: Tree&) {
    let root = tree_root(f, from);
    retain(f, root);
    set_tree_root(f, to, root);
    to.ranges.clear();
    to.ranges.append(from.ranges);
}

// Adjust the tree to a change of the source, before it is parsed again.
fn edit_tree(f: Forest&, t: Tree&, edit: InputEdit) {
    for &range in t.ranges { edit_range(range, edit); }
    edit_subtree(f, t.root, edit);
}
