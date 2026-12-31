// Port of Tree-sitter's get_changed_ranges.c, see LICENSE-tree-sitter.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.subtree;
import tree_sitter.cursor;

fn add_range(ranges: Range[>..]&, start: Length, end: Length) {
    if ranges.len > 0 {
        let last .= ranges[ranges.len-1];
        if start.bytes <= last.end_byte {
            last.end_byte = end.bytes;
            last.end = extent(end);
            return;
        }
    }
    if start.bytes < end.bytes {
        ranges.push(Range { start_byte: start.bytes, end_byte: end.bytes, start: extent(start), end: extent(end) });
    }
}

// `ranges` are ordered, and those before `first` end before `start`.
fn ranges_intersect(ranges: const Range[:], first: i64, start: u32, end: u32) -> bool {
    for range in ranges[first..] {
        if range.end_byte > start { return range.start_byte < end; }
    }
    false
}

// The next place where a list of ranges begins or ends.
fn next_boundary(ranges: const Range[:], index: i64, inside: bool) -> Length {
    if index >= ranges.len { return max_length(); }
    let range .= ranges[index];
    if inside { length_at(range.end_byte,range.end) } else { length_at(range.start_byte,range.start) }
}

// Append the text that only one of the two lists covers.
fn range_differences(old: const Range[:], fresh: const Range[:], differences: Range[>..]&) {
    var old_index = 0;
    var new_index = 0;
    var at = Length {};
    var in_old = false;
    var in_new = false;
    while old_index < old.len || new_index < fresh.len {
        let next_old = next_boundary(old,old_index,in_old);
        let next_new = next_boundary(fresh,new_index,in_new);
        let next = if next_new.bytes <= next_old.bytes { next_new } else { next_old };
        if in_old != in_new { add_range(differences,at,next); }
        if next_old.bytes == next.bytes {
            if in_old { old_index += 1; }
            in_old = !in_old;
        }
        if next_new.bytes == next.bytes {
            if in_new { new_index += 1; }
            in_new = !in_new;
        }
        at = next;
    }
}

// ---- comparing trees -----------------------------------------------------

// Walks the visible nodes of a tree and the padding before them.
struct TreeWalk {
    visible_depth: i64 = 1,
    in_padding: bool = false,
    previous_external_token: u64 = 0,
    stack: CursorEntry[>..<] = [],
}

struct VisibleState { tree: u64 = 0, alias: i64 = 0, start: u32 = 0 }

const DIFFERS = 0;
const MAY_DIFFER = 1;
const MATCHES = 2;

fn walk_top(it: const TreeWalk&) -> CursorEntry { it.stack[it.stack.len-1] }

fn walk_start(f: const Forest&, it: const TreeWalk&) -> Length {
    let entry = walk_top(it);
    if it.in_padding { entry.position } else { length_add(entry.position,subtree_padding(f,entry.subtree)) }
}

fn walk_end(f: const Forest&, it: const TreeWalk&) -> Length {
    let entry = walk_top(it);
    let start = length_add(entry.position,subtree_padding(f,entry.subtree));
    if it.in_padding { start } else { length_add(start,subtree_size(f,entry.subtree)) }
}

fn walk_alias(f: const Forest&, lang: const language::Language&, it: const TreeWalk&, i: i64) -> i64 {
    if i == 0 { return 0; }
    language::alias_at(lang,subtree_production_id(f,it.stack[i-1].subtree),it.stack[i].structural_index)
}

fn walk_is_visible(f: const Forest&, lang: const language::Language&, it: const TreeWalk&) -> bool {
    has(f,walk_top(it).subtree,VISIBLE) || walk_alias(f,lang,it,it.stack.len-1) != 0
}

// The innermost visible node here, or in padding the one around it.
fn visible_state(f: const Forest&, lang: const language::Language&, it: const TreeWalk&) -> VisibleState {
    var i = it.stack.len-1;
    if it.in_padding { i -= 1; }
    var alias = 0;
    while i >= 0 {
        let entry = it.stack[i];
        // C keeps the alias of a child where the root has none.
        if i > 0 { alias = walk_alias(f,lang,it,i); }
        if alias != 0 || has(f,entry.subtree,VISIBLE) {
            return VisibleState { tree: entry.subtree, alias: alias, start: entry.position.bytes };
        }
        i -= 1;
    }
    VisibleState { alias: alias, .. }
}

fn walk_ascend(f: const Forest&, lang: const language::Language&, it: TreeWalk&) {
    if it.stack.len == 0 { return; }
    if !it.in_padding && walk_is_visible(f,lang,it) { it.visible_depth -= 1; }
    if walk_top(it).child_index > 0 { it.in_padding = false; }
    it.stack.pop();
}

fn note_external_token(f: const Forest&, it: TreeWalk&, t: u64) {
    if has(f,t,EXTERNAL_TOKENS) { it.previous_external_token = last_external_token(f,t); }
}

// Go down to the first visible node that ends after `goal`.
fn walk_descend(f: const Forest&, lang: const language::Language&, it: TreeWalk&, goal: u32) -> bool {
    if it.in_padding { return false; }
    loop {
        let entry = walk_top(it);
        var position = entry.position;
        var structural = 0;
        var descended = false;
        for i in subtree_child_count(f,entry.subtree) {
            let child = subtree_child(f,entry.subtree,i);
            let left = length_add(position,subtree_padding(f,child));
            let right = length_add(left,subtree_size(f,child));
            if right.bytes > goal {
                it.stack.push(CursorEntry {
                    subtree: child, position: position, child_index: i as! u32, structural_index: structural as! u32, ..
                });
                if walk_is_visible(f,lang,it) {
                    if left.bytes > goal { it.in_padding = true; } else { it.visible_depth += 1; }
                    return true;
                }
                descended = true;
                break;
            }
            position = right;
            if !has(f,child,EXTRA) { structural += 1; }
            note_external_token(f,it,child);
        }
        if !descended { return false; }
    }
}

fn walk_advance(f: const Forest&, lang: const language::Language&, it: TreeWalk&) {
    if it.in_padding {
        it.in_padding = false;
        if walk_is_visible(f,lang,it) { it.visible_depth += 1; } else { walk_descend(f,lang,it,0); }
        return;
    }
    loop {
        if walk_is_visible(f,lang,it) { it.visible_depth -= 1; }
        let entry = it.stack.pop();
        if it.stack.len == 0 { return; }
        let parent = walk_top(it).subtree;
        note_external_token(f,it,entry.subtree);
        let index = entry.child_index as i64+1;
        if index >= subtree_child_count(f,parent) { continue; }
        let next = subtree_child(f,parent,index);
        let step: u32 = if has(f,entry.subtree,EXTRA) { 0 } else { 1 };
        it.stack.push(CursorEntry {
            subtree: next, position: length_add(entry.position,subtree_total_size(f,entry.subtree)),
            child_index: index as! u32, structural_index: entry.structural_index+step, ..
        });
        if !walk_is_visible(f,lang,it) { walk_descend(f,lang,it,0); }
        else if subtree_padding(f,next).bytes > 0 { it.in_padding = true; }
        else { it.visible_depth += 1; }
        return;
    }
}

fn compare_walks(f: const Forest&, lang: const language::Language&, old: const TreeWalk&, new: const TreeWalk&) -> i64 {
    let a = visible_state(f,lang,old);
    let b = visible_state(f,lang,new);
    if a.tree == 0 && b.tree == 0 { return MATCHES; }
    if a.tree == 0 || b.tree == 0 { return DIFFERS; }
    let symbol = subtree_symbol(f,a.tree);
    if a.alias != b.alias || symbol != subtree_symbol(f,b.tree) { return DIFFERS; }
    let old_state = subtree_parse_state(f,a.tree);
    let new_state = subtree_parse_state(f,b.tree);
    let external = has(f,a.tree,EXTERNAL_TOKENS);
    if a.start != b.start || symbol == language::ERROR ||
       subtree_size(f,a.tree).bytes != subtree_size(f,b.tree).bytes ||
       old_state == NO_STATE || new_state == NO_STATE ||
       (old_state == ERROR_STATE) != (new_state == ERROR_STATE) ||
       subtree_error_cost(f,a.tree) != subtree_error_cost(f,b.tree) ||
       external != has(f,b.tree,EXTERNAL_TOKENS) || has(f,a.tree,HAS_CHANGES) ||
       (external && !scanner_state_eq(f,old.previous_external_token,new.previous_external_token)) {
        return MAY_DIFFER;
    }
    MATCHES
}

// Append the ranges in which the visible structure of two trees differs.
// The old tree has to be edited to match the new source.
fn changed_ranges(f: const Forest&, lang: const language::Language&, old: const Tree&, new: const Tree&,
                  changed: Range[>..]&) {
    var differences: Range[>..] = [];
    range_differences(old.ranges,new.ranges,differences);
    var difference = 0;
    let old_root = tree_root(f,old);
    let new_root = tree_root(f,new);
    var a = TreeWalk { stack: [CursorEntry { subtree: old_root, .. }], .. };
    var b = TreeWalk { stack: [CursorEntry { subtree: new_root, .. }], .. };
    var position = walk_start(f,a);
    var next = walk_start(f,b);
    if position.bytes < next.bytes {
        add_range(changed,position,next);
        position = next;
    } else if position.bytes > next.bytes {
        add_range(changed,next,position);
        next = position;
    }
    while a.stack.len > 0 && b.stack.len > 0 {
        var order = compare_walks(f,lang,a,b);
        // Equal subtrees may still contain text that is newly included.
        if order == MATCHES && ranges_intersect(differences,difference,position.bytes,walk_end(f,a).bytes) {
            order = MAY_DIFFER;
        }
        var is_changed = order == DIFFERS;
        if order == MATCHES { next = walk_end(f,a); }
        else if order == DIFFERS { next = length_min(walk_end(f,a),walk_end(f,b)); }
        else if walk_descend(f,lang,a,position.bytes) {
            if !walk_descend(f,lang,b,position.bytes) {
                is_changed = true;
                next = walk_end(f,a);
            }
        } else if walk_descend(f,lang,b,position.bytes) {
            is_changed = true;
            next = walk_end(f,b);
        } else { next = length_min(walk_end(f,a),walk_end(f,b)); }

        // Bring both to the new position, and to the same depth.
        while a.stack.len > 0 && walk_end(f,a).bytes <= next.bytes { walk_advance(f,lang,a); }
        while b.stack.len > 0 && walk_end(f,b).bytes <= next.bytes { walk_advance(f,lang,b); }
        while a.visible_depth > b.visible_depth { walk_ascend(f,lang,a); }
        while b.visible_depth > a.visible_depth { walk_ascend(f,lang,b); }
        if is_changed { add_range(changed,position,next); }
        position = next;
        while difference < differences.len && differences[difference].end_byte <= position.bytes { difference += 1; }
    }
    let old_size = subtree_total_size(f,old_root);
    let new_size = subtree_total_size(f,new_root);
    if old_size.bytes < new_size.bytes { add_range(changed,old_size,new_size); }
    else if new_size.bytes < old_size.bytes { add_range(changed,new_size,old_size); }
}
