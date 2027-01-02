// Port of Tree-sitter's tree_cursor.c, see LICENSE-tree-sitter. The cursor
// keeps the path from its root to the current node, with the hidden nodes
// in between. Moving it is cheaper than asking a node for its relatives.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.subtree;
import tree_sitter.node;

struct CursorEntry {
    slot: u32 = 0,
    subtree: u64 = 0,
    position: Length = Length {},
    child_index: u32 = 0,
    structural_index: u32 = 0,
    descendant_index: u32 = 0,
}

struct TreeCursor {
    root: u32 = 0,          // id of the tree's root
    root_alias: u32 = 0,
    stack: CursorEntry[>..<] = [],
}

const STEP_NONE = 0;
const STEP_HIDDEN = 1;
const STEP_VISIBLE = 2;

fn cursor_reset(c: TreeCursor&, n: Node) {
    c.root = n.root;
    c.root_alias = n.alias;
    c.stack.clear();
    c.stack.push(CursorEntry { slot: n.id, subtree: n.subtree, position: n.position, .. });
}

fn cursor_copy(from: const TreeCursor&, to: TreeCursor&) {
    to.root = from.root;
    to.root_alias = from.root_alias;
    to.stack.clear();
    to.stack.append(from.stack);
}

fn top(c: const TreeCursor&) -> CursorEntry { c.stack[c.stack.len-1] }

fn cursor_subtree(c: const TreeCursor&) -> u64 { c.stack[c.stack.len-1].subtree }

// The alias that the parent of a stack entry gives to it.
fn entry_alias(f: const Forest&, lang: const language::Language&, c: const TreeCursor&, i: i64) -> i64 {
    language::alias_at(lang, subtree_production_id(f, c.stack[i-1].subtree), c.stack[i].structural_index)
}

fn is_entry_visible(f: const Forest&, lang: const language::Language&, c: const TreeCursor&, i: i64) -> bool {
    let flags = subtree_flags(f, c.stack[i].subtree);
    i == 0 || flags & VISIBLE != 0 || (flags & EXTRA == 0 && entry_alias(f, lang, c, i) != 0)
}

// ---- children ------------------------------------------------------------

struct CursorChildren {
    slot: i64,              // of the first child
    count: i64,
    production_id: i64,
    index: i64 = 0,
    structural_index: i64 = 0,
    descendant_index: u32 = 0,
    position: Length = Length {},
}

fn cursor_children(f: const Forest&, lang: const language::Language&, c: const TreeCursor&) -> CursorChildren {
    let last = top(c);
    let count = subtree_child_count(f, last.subtree);
    if count == 0 { return CursorChildren { slot: 0, count: 0, production_id: 0, .. }; }
    let own: u32 = if is_entry_visible(f, lang, c, c.stack.len-1) { 1 } else { 0 };
    CursorChildren {
        slot: f.nodes[last.subtree >> 1].children, count: count,
        production_id: subtree_production_id(f, last.subtree), position: last.position,
        descendant_index: last.descendant_index+own, ..
    }
}

fn child_entry(f: const Forest&, it: const CursorChildren&) -> CursorEntry {
    let slot = it.slot+it.index;
    CursorEntry {
        slot: slot as! u32, subtree: f.slots[slot], position: it.position, child_index: it.index as! u32,
        structural_index: it.structural_index as! u32, descendant_index: it.descendant_index,
    }
}

// Yields the next child and whether it is visible.
fn cursor_next_child(f: const Forest&, lang: const language::Language&, it: CursorChildren&,
                     out: CursorEntry&) -> bool, bool {
    if it.index >= it.count { return false, false; }
    out = child_entry(f, it);
    let flags = subtree_flags(f, out.subtree);
    var visible = flags & VISIBLE != 0;
    if flags & EXTRA == 0 {
        if !visible { visible = language::alias_at(lang, it.production_id, it.structural_index) != 0; }
        it.structural_index += 1;
    }
    it.descendant_index += subtree_visible_descendant_count(f, out.subtree)+(if visible { 1 } else { 0 });
    it.position = length_add(it.position, subtree_size(f, out.subtree));
    it.index += 1;
    if it.index < it.count {
        it.position = length_add(it.position, subtree_padding(f, f.slots[it.slot+it.index]));
    }
    return true, visible;
}

// A position that yields `a` when `b` is added. It is undefined if `b`
// spans lines, and then has to be found from the parent.
fn backtrack(a: Length, b: Length) -> Length {
    if is_undefined(a) || b.row != 0 { return undefined_length(); }
    Length { bytes: a.bytes-b.bytes, row: a.row, column: a.column-b.column }
}

// The mirror image of cursor_next_child, without descendant_index. C tests
// the low byte of the index for -1, so it finds no sibling before the 256th
// child either. Selections in Helix depend on that.
fn cursor_previous_child(f: const Forest&, lang: const language::Language&, it: CursorChildren&,
                         out: CursorEntry&) -> bool, bool {
    if it.index & 255 == 255 || it.count == 0 { return false, false; }
    out = child_entry(f, it);
    out.descendant_index = 0;
    let flags = subtree_flags(f, out.subtree);
    var visible = flags & VISIBLE != 0;
    it.position = backtrack(it.position, subtree_padding(f, out.subtree));
    it.index -= 1;
    if flags & EXTRA == 0 && it.production_id != 0 {
        if language::alias_at(lang, it.production_id, it.structural_index) != 0 { visible = true; }
        if it.structural_index > 0 { it.structural_index -= 1; }
    }
    if it.index >= 0 {
        it.position = backtrack(it.position, subtree_size(f, f.slots[it.slot+it.index]));
    }
    return true, visible;
}

fn cursor_neighbor(f: const Forest&, lang: const language::Language&, it: CursorChildren&, out: CursorEntry&,
                   forward: bool) -> bool, bool {
    if forward { cursor_next_child(f, lang, it, out) } else { cursor_previous_child(f, lang, it, out) }
}

// ---- moves ---------------------------------------------------------------

// Move to the first child that is visible or has visible descendants.
fn cursor_first_child_step(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> i64 {
    var it = cursor_children(f, lang, c);
    var entry = CursorEntry {};
    loop {
        let found, visible = cursor_next_child(f, lang, it, entry);
        if !found { return STEP_NONE; }
        if visible || subtree_visible_child_count(f, entry.subtree) > 0 {
            c.stack.push(entry);
            return if visible { STEP_VISIBLE } else { STEP_HIDDEN };
        }
    }
}

fn cursor_first_child(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> bool {
    loop {
        let step = cursor_first_child_step(f, lang, c);
        if step != STEP_HIDDEN { return step == STEP_VISIBLE; }
    }
}

fn cursor_last_child_step(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> i64 {
    var it = cursor_children(f, lang, c);
    var entry = CursorEntry {};
    var last = CursorEntry {};
    var step = STEP_NONE;
    loop {
        let found, visible = cursor_next_child(f, lang, it, entry);
        if !found { break; }
        if visible || subtree_visible_child_count(f, entry.subtree) > 0 {
            last = entry;
            step = if visible { STEP_VISIBLE } else { STEP_HIDDEN };
        }
    }
    if step != STEP_NONE { c.stack.push(last); }
    step
}

fn cursor_last_child(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> bool {
    loop {
        let step = cursor_last_child_step(f, lang, c);
        if step != STEP_HIDDEN { return step == STEP_VISIBLE; }
    }
}

// Move to the first visible child that ends after a position, and return
// its index among the visible children or -1.
fn cursor_first_child_for(f: const Forest&, lang: const language::Language&, c: TreeCursor&,
                          byte: i64, point: Point = Point {}) -> i64 {
    let depth = c.stack.len;
    var index = 0;
    var it = cursor_children(f, lang, c);
    var entry = CursorEntry {};
    loop {
        let found, visible = cursor_next_child(f, lang, it, entry);
        if !found { break; }
        let end = length_add(entry.position, subtree_size(f, entry.subtree));
        let count = subtree_visible_child_count(f, entry.subtree);
        if end.bytes > byte && point_lt(point, extent(end)) {
            if visible {
                c.stack.push(entry);
                return index;
            }
            if count > 0 {
                c.stack.push(entry);
                it = cursor_children(f, lang, c);
            }
        } else if visible { index += 1; } else { index += count; }
    }
    c.stack.resize(depth, CursorEntry {});
    -1
}

// Move to a visible child by its index. Steps back to it would lose track of
// the aliases after an extra node, as in C.
fn cursor_child(f: const Forest&, lang: const language::Language&, c: TreeCursor&, index: i64) -> bool {
    let depth = c.stack.len;
    var left = index;
    var it = cursor_children(f, lang, c);
    var entry = CursorEntry {};
    loop {
        let found, visible = cursor_next_child(f, lang, it, entry);
        if !found { break; }
        let count = if visible { 1 } else { subtree_visible_child_count(f, entry.subtree) };
        if left >= count { left -= count; continue; }
        c.stack.push(entry);
        if visible { return true; }
        it = cursor_children(f, lang, c);
    }
    c.stack.resize(depth, CursorEntry {});
    false
}

// Move to the next or the previous sibling. Hidden parents are transparent.
fn sibling_step(f: const Forest&, lang: const language::Language&, c: TreeCursor&, forward: bool) -> i64 {
    let depth = c.stack.len;
    var saved = depth;
    while saved > 1 {
        var entry = c.stack[saved-1];
        // Look at the children of the entry below without dropping this
        // one, so that a failed search leaves the cursor as it was.
        var it = children_from(f, lang, c, saved-2, entry);
        let _, self_visible = cursor_neighbor(f, lang, it, entry, forward);
        if self_visible && saved < depth { return STEP_NONE; }
        loop {
            let found, visible = cursor_neighbor(f, lang, it, entry, forward);
            if !found { break; }
            if visible || subtree_visible_child_count(f, entry.subtree) > 0 {
                c.stack.resize(saved-1, CursorEntry {});
                c.stack.push(entry);
                return if visible { STEP_VISIBLE } else { STEP_HIDDEN };
            }
        }
        saved -= 1;
    }
    STEP_NONE
}

fn children_from(f: const Forest&, lang: const language::Language&, c: const TreeCursor&, parent: i64,
                 child: CursorEntry) -> CursorChildren {
    let t = c.stack[parent].subtree;
    CursorChildren {
        slot: f.nodes[t >> 1].children, count: subtree_child_count(f, t),
        production_id: subtree_production_id(f, t), index: child.child_index,
        structural_index: child.structural_index, descendant_index: child.descendant_index, position: child.position,
    }
}

fn cursor_next_sibling_step(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> i64 {
    sibling_step(f, lang, c, true)
}

fn cursor_next_sibling(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> bool {
    let step = cursor_next_sibling_step(f, lang, c);
    if step == STEP_HIDDEN { cursor_first_child(f, lang, c); }
    step != STEP_NONE
}

fn cursor_previous_sibling_step(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> i64 {
    let step = sibling_step(f, lang, c, false);
    if step != STEP_NONE && is_undefined(top(c).position) { restore_position(f, c); }
    step
}

// Columns cannot be subtracted across lines. Add up the preceding siblings
// from the start of the parent instead.
fn restore_position(f: const Forest&, c: TreeCursor&) {
    let parent = c.stack[c.stack.len-2];
    let last .= c.stack[c.stack.len-1];
    let children = subtree_children(f, parent.subtree);
    var position = parent.position;
    for i in last.child_index {
        // The first child starts where the parent does.
        let size = if i == 0 { subtree_size(f, children[0]) } else { subtree_total_size(f, children[i]) };
        position = length_add(position, size);
    }
    if last.child_index > 0 { position = length_add(position, subtree_padding(f, last.subtree)); }
    last.position = position;
}

fn cursor_previous_sibling(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> bool {
    let step = cursor_previous_sibling_step(f, lang, c);
    if step == STEP_HIDDEN { cursor_last_child(f, lang, c); }
    step != STEP_NONE
}

fn cursor_parent(f: const Forest&, lang: const language::Language&, c: TreeCursor&) -> bool {
    var i = c.stack.len-2;
    while i >= 0 {
        if is_entry_visible(f, lang, c, i) {
            c.stack.resize(i+1, CursorEntry {});
            return true;
        }
        i -= 1;
    }
    false
}

// Move to the node with an index in preorder, relative to the root of the
// cursor.
fn cursor_descendant(f: const Forest&, lang: const language::Language&, c: TreeCursor&, goal: i64) {
    loop {
        let i = c.stack.len-1;
        let entry = top(c);
        let own = if is_entry_visible(f, lang, c, i) { 1 } else { 0 };
        let past = entry.descendant_index+own+subtree_visible_descendant_count(f, entry.subtree);
        if entry.descendant_index <= goal && past > goal { break; }
        if i == 0 { return; }
        c.stack.pop();
    }
    var it = cursor_children(f, lang, c);
    var entry = CursorEntry {};
    while it.descendant_index <= goal {
        let found, visible = cursor_next_child(f, lang, it, entry);
        if !found { return; }
        if it.descendant_index <= goal { continue; }
        c.stack.push(entry);
        if visible && entry.descendant_index == goal { return; }
        it = cursor_children(f, lang, c);
    }
}

// ---- the current node ----------------------------------------------------

fn cursor_node(f: const Forest&, lang: const language::Language&, c: const TreeCursor&) -> Node {
    let i = c.stack.len-1;
    var alias: i64 = 0;
    if !has(f, c.stack[i].subtree, EXTRA) {
        alias = if i > 0 { entry_alias(f, lang, c, i) } else { c.root_alias };
    }
    entry_node(c, i, alias)
}

fn entry_node(c: const TreeCursor&, i: i64, alias: i64) -> Node {
    let entry .= c.stack[i];
    Node { id: entry.slot, root: c.root, subtree: entry.subtree, position: entry.position, alias: alias as! u32 }
}

fn cursor_parent_node(f: const Forest&, lang: const language::Language&, c: const TreeCursor&) -> Node {
    var i = c.stack.len-2;
    while i >= 0 {
        let alias = if i > 0 { entry_alias(f, lang, c, i) } else { 0 };
        if i == 0 || alias != 0 || has(f, c.stack[i].subtree, VISIBLE) { return entry_node(c, i, alias); }
        i -= 1;
    }
    Node {}
}

fn cursor_descendant_index(c: const TreeCursor&) -> i64 { top(c).descendant_index }

fn cursor_depth(f: const Forest&, lang: const language::Language&, c: const TreeCursor&) -> i64 {
    var depth = 0;
    for i in 1..c.stack.len { if is_entry_visible(f, lang, c, i) { depth += 1; } }
    depth
}

// The field of the current node or zero. Fields can refer to it through its
// hidden ancestors.
fn cursor_field(f: const Forest&, lang: const language::Language&, c: const TreeCursor&) -> i64 {
    var i = c.stack.len-1;
    while i > 0 {
        let entry .= c.stack[i];
        if i != c.stack.len-1 && is_entry_visible(f, lang, c, i) { return 0; }
        if has(f, entry.subtree, EXTRA) { return 0; }
        let field = direct_field(lang, subtree_production_id(f, c.stack[i-1].subtree), entry.structural_index);
        if field != 0 { return field; }
        i -= 1;
    }
    0
}

// ---- facts for queries ---------------------------------------------------

struct CursorStatus {
    field: i64 = 0,
    has_later_siblings: bool = false,
    has_later_named_siblings: bool = false,
    can_have_later_siblings_with_this_field: bool = false,
    supertypes: u16[..8] = [],
}

// Everything a query has to know about the current node and its hidden
// ancestors.
fn cursor_status(f: const Forest&, lang: const language::Language&, c: const TreeCursor&, status: CursorStatus&) {
    status = CursorStatus {};
    var i = c.stack.len-1;
    while i > 0 {
        let entry .= c.stack[i];
        let parent = c.stack[i-1].subtree;
        let aliases = language::alias_sequence(lang, subtree_production_id(f, parent));
        let symbol = aliased_symbol(f, aliases, entry.subtree, entry.structural_index);
        let metadata = language::symbol_metadata(lang, symbol);
        if i != c.stack.len-1 && metadata & language::VISIBLE != 0 { return; }
        if metadata & language::SUPERTYPE != 0 && status.supertypes.len < status.supertypes.cap {
            status.supertypes.push(symbol as! u16);
        }
        if !status.has_later_siblings { find_later_siblings(f, lang, aliases, parent, entry, status); }
        if !has(f, entry.subtree, EXTRA) { find_field(f, lang, parent, entry.structural_index, status); }
        i -= 1;
    }
}

fn aliased_symbol(f: const Forest&, aliases: const u16[:], t: u64, structural_index: i64) -> i64 {
    if aliases.len > 0 && !has(f, t, EXTRA) && aliases[structural_index] != 0 { return aliases[structural_index]; }
    subtree_symbol(f, t)
}

fn find_later_siblings(f: const Forest&, lang: const language::Language&, aliases: const u16[:], parent: u64,
                       entry: const CursorEntry&, status: CursorStatus&) {
    var structural: i64 = entry.structural_index;
    if !has(f, entry.subtree, EXTRA) { structural += 1; }
    for sibling in subtree_children(f, parent)[entry.child_index as i64+1..] {
        let metadata = language::symbol_metadata(lang, aliased_symbol(f, aliases, sibling, structural));
        var named = false;
        if metadata & language::VISIBLE != 0 {
            status.has_later_siblings = true;
            named = metadata & language::NAMED != 0;
        } else if subtree_visible_child_count(f, sibling) > 0 {
            status.has_later_siblings = true;
            named = f.nodes[sibling >> 1].named_child_count > 0;
        }
        if named {
            status.has_later_named_siblings = true;
            return;
        }
        if !has(f, sibling, EXTRA) { structural += 1; }
    }
}

fn find_field(f: const Forest&, lang: const language::Language&, parent: u64, structural_index: i64,
              status: CursorStatus&) {
    let production = subtree_production_id(f, parent);
    if status.field == 0 { status.field = direct_field(lang, production, structural_index); }
    if status.field == 0 { return; }
    for entry in language::field_map(lang, production) {
        if language::entry_field(entry) == status.field && language::entry_child(entry) > structural_index {
            status.can_have_later_siblings_with_this_field = true;
            return;
        }
    }
}
