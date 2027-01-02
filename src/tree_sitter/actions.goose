// What the parse tables tell the parser to do, from Tree-sitter's parser.c,
// see LICENSE-tree-sitter.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.subtree;
import tree_sitter.stack;
import tree_sitter.parse_state;
import tree_sitter.repetition;

const MAX_VERSION_OVERFLOW = 4;

// Whether `right` should replace `left`.
fn select_tree(p: Parser&, left: u64, right: u64) -> bool {
    let left_cost = subtree_error_cost(p.f, left);
    let right_cost = subtree_error_cost(p.f, right);
    if left_cost != right_cost { return right_cost < left_cost; }
    let left_precedence = subtree_dynamic_precedence(p.f, left);
    let right_precedence = subtree_dynamic_precedence(p.f, right);
    if left_precedence != right_precedence { return right_precedence > left_precedence; }
    left_cost > 0 || compare_subtrees(p.f, p.lang, left, right) > 0
}

fn shift(p: Parser&, version: i64, state: i64, lookahead: u64, extra: bool) {
    let is_leaf = subtree_child_count(p.f, lookahead) == 0;
    var t = lookahead;
    if is_leaf && extra != has(p.f, t, EXTRA) { t = set_flag(p.f, make_mut(p.f, t), EXTRA, extra); }
    stack_push(p.s, p.f, version, t, !is_leaf, state);
    if has(p.f, t, EXTERNAL_TOKENS) {
        set_last_external_token(p.s, p.f, version, last_external_token(p.f, t));
    }
}

fn release_popped(p: Parser&, first: i64, past: i64) { for t in p.s.popped[first..past] { release(p.f, t); } }

// The end of a run of popped subtrees without its trailing extras. They go
// back on the stack after the parent and do not become its children.
fn without_extras(p: Parser&, slice: StackSlice) -> i64 {
    var past = slice.past;
    while past > slice.first && has(p.f, p.s.popped[past-1], EXTRA) { past -= 1; }
    past
}

fn set_fragile(n: HeapSubtree&) {
    n.flags |= FRAGILE_LEFT|FRAGILE_RIGHT;
    n.parse_state = NO_STATE;
}

// The same as `reduce` for the usual case: one version, one way down, and
// nothing else holds the nodes on it. The children move to the parent and
// the head changes in place, so no reference has to be counted. Returns
// false, with nothing done, in any other case.
fn reduce_in_place(p: Parser&, action: ReduceAction, repeats: bool, ends_extra: bool) -> bool {
    let top: i64 = p.s.heads[0].node;
    let end: i64 = p.s.nodes[top].state;
    let children = owned_children(p.s, p.f, top, action.count);
    if children < 0 { return false; }
    let first = if children > 0 { take_run(p.f, children) } else { 0 };
    let below = move_subtrees(p.s, p.f, top, first, children);
    let parent = new_parent(p.f, p.lang, action.symbol, first, children, action.production_id);

    let state: i64 = p.s.nodes[below].state;
    let next = language::next_state(p.lang, state, action.symbol);
    let n .= p.f.nodes[parent >> 1];
    if ends_extra && next == state { n.flags |= EXTRA; }
    if repeats { set_fragile(n); } else { n.parse_state = state as! u16; }
    mark_whole(p.f, p.lang, parent, state, next, end, true);
    n.dynamic_precedence += action.dynamic_precedence;
    p.s.heads[0].node = new_stack_node(p.s, p.f, below, parent, false, next) as! u32;
    true
}

// Pop the children of a production and push their parent. Earlier merges
// can leave several paths, and each makes a parent on a version of its own
// unless it leads to the same place. Returns the first new version.
fn reduce(p: Parser&, version: i64, action: ReduceAction, fragile: bool, repeats: bool, ends_extra: bool) -> i64 {
    let initial_count = version_count(p.s);
    let end = stack_state(p.s, version);
    pop_count(p.s, p.f, version, action.count);
    let halted = halted_version_count(p.s);
    let slice_count = p.s.slices.len;
    var removed = 0;
    var i = 0;
    while i < slice_count {
        let slice = p.s.slices[i];
        let slice_version = slice.version-removed;
        i += 1;
        // Too many versions may exist until the stack is condensed, but
        // not without limit.
        if slice_version > MAX_VERSIONS+MAX_VERSION_OVERFLOW+halted {
            remove_version(p.s, p.f, slice_version);
            release_popped(p, slice.first, slice.past);
            removed += 1;
            while i < slice_count && p.s.slices[i].version == slice.version {
                release_popped(p, p.s.slices[i].first, p.s.slices[i].past);
                i += 1;
            }
            continue;
        }

        var extras = without_extras(p, slice);
        var past = slice.past;
        var parent = new_node(p.f, p.lang, action.symbol, p.s.popped[slice.first..extras], action.production_id);
        // Choose between paths that lead to the same node.
        while i < slice_count && p.s.slices[i].version == slice.version {
            let other = p.s.slices[i];
            i += 1;
            let other_extras = without_extras(p, other);
            let children = p.s.popped[other.first..other_extras];
            let candidate = new_node(p.f, p.lang, action.symbol, children, action.production_id);
            if select_tree(p, parent, candidate) {
                release_popped(p, extras, past);
                release(p.f, parent);
                parent = candidate;
                extras = other_extras;
                past = other.past;
            } else {
                release(p.f, candidate);
                release_popped(p, other_extras, other.past);
            }
        }

        let state = stack_state(p.s, slice_version);
        let next = language::next_state(p.lang, state, action.symbol);
        let n .= p.f.nodes[parent >> 1];
        if ends_extra && next == state { n.flags |= EXTRA; }
        let forked = slice_count > 1 || initial_count > 1;
        if fragile || forked { set_fragile(n); } else { n.parse_state = state as! u16; }
        mark_whole(p.f, p.lang, parent, state, next, end, !forked && (!fragile || repeats));
        n.dynamic_precedence += action.dynamic_precedence;

        stack_push(p.s, p.f, slice_version, parent, false, next);
        for at in extras..past { stack_push(p.s, p.f, slice_version, p.s.popped[at], false, next); }
        for other in slice_version {
            if other != version && merge_versions(p.s, p.f, other, slice_version) {
                removed += 1;
                break;
            }
        }
    }
    if version_count(p.s) > initial_count { initial_count } else { NO_VERSION }
}

fn accept(p: Parser&, version: i64, lookahead: u64) {
    stack_push(p.s, p.f, version, lookahead, false, 1);
    pop_all(p.s, p.f, version);
    for slice in p.s.slices {
        let root = root_from(p, slice_subtrees(p.s, slice));
        p.accept_count += 1;
        if p.finished == 0 { p.finished = root; }
        else if select_tree(p, p.finished, root) {
            release(p.f, p.finished);
            p.finished = root;
        } else { release(p.f, root); }
    }
    remove_version(p.s, p.f, p.s.slices[0].version);
    halt(p.s, version);
}

// The extras around the start symbol and the end token become children of
// the root.
fn root_from(p: Parser&, trees: const u64[:]) -> u64 {
    var at = trees.len-1;
    // Only a damaged grammar accepts nothing but extras.
    while at > 0 && has(p.f, trees[at], EXTRA) { at -= 1; }
    let start = trees[at];
    p.w.trees.clear();
    p.w.trees.append(trees[..at]);
    if subtree_child_count(p.f, start) > 0 {
        for child in subtree_children(p.f, start) {
            retain(p.f, child);
            p.w.trees.push(child);
        }
    }
    p.w.trees.append(trees[at+1..]);
    let root = new_node(p.f, p.lang, subtree_symbol(p.f, start), p.w.trees, subtree_production_id(p.f, start));
    release(p.f, start);
    root
}

// Perform every reduction that is possible in the versions from `first` on.
// With a symbol, keep only the versions that can then shift it.
fn all_potential_reductions(p: Parser&, first: i64, symbol: i64) -> bool {
    let initial_count = version_count(p.s);
    var can_shift = false;
    var version = first;
    var round = 0;
    loop {
        let count = version_count(p.s);
        if version >= count { return can_shift; }
        var merged = false;
        for i in initial_count..version {
            if merge_versions(p.s, p.f, i, version) {
                merged = true;
                break;
            }
        }
        if merged {
            round += 1;
            continue;
        }

        let shifts = collect_reductions(p, stack_state(p.s, version), symbol);
        var reduced = NO_VERSION;
        for action in p.w.actions { reduced = reduce(p, version, action, true, false, false); }
        round += 1;
        if shifts { can_shift = true; }
        else if reduced != NO_VERSION && round <= MAX_VERSIONS {
            renumber_version(p.s, p.f, reduced, version);
            continue;
        } else if symbol != 0 { remove_version(p.s, p.f, version); }
        version = if version == first { count } else { version+1 };
    }
}

// Collect the distinct reductions in a state, for one symbol or for all.
// Returns whether something can be shifted as well.
fn collect_reductions(p: Parser&, state: i64, symbol: i64) -> bool {
    var shifts = false;
    p.w.actions.clear();
    let first = max(symbol, 1);
    let past = if symbol != 0 { symbol+1 } else { p.lang.token_count };
    for candidate in first..past {
        let entry = language::table_entry(p.lang, state, candidate);
        for action in p.lang.parse_actions[entry+1..entry+1+language::action_count(p.lang, entry)] {
            let kind = language::action_type(action);
            if kind == language::SHIFT || kind == language::RECOVER {
                if !language::shift_extra(action) && !language::shift_repetition(action) { shifts = true; }
            } else if kind == language::REDUCE && language::reduce_child_count(action) > 0 {
                add_reduction(p.w.actions, reduction(action));
            }
        }
    }
    shifts
}

fn reduction(action: u64) -> ReduceAction {
    ReduceAction {
        symbol: language::reduce_symbol(action), count: language::reduce_child_count(action),
        dynamic_precedence: language::reduce_dynamic_precedence(action) as! i32,
        production_id: language::reduce_production_id(action),
    }
}

fn add_reduction(actions: ReduceAction[>..<]&, action: ReduceAction) {
    for known in actions { if known.symbol == action.symbol && known.count == action.count { return; } }
    actions.push(action);
}
