// Reuse of long repetitions as a whole. This is not in Tree-sitter. There a
// parent that joins two parts of a repetition is always fragile, because its
// entry in the parse table has a second action, to go on with the next part,
// which is never taken. So every edit costs a step for each item in all the
// lists around it. Here it costs a few for each level of their balanced trees.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.subtree;

inline fn is_fragile(f: const Forest&, t: u64) -> bool { has(f, t, FRAGILE_LEFT|FRAGILE_RIGHT) }

// Whether the parser may reuse an unchanged subtree, where it began before.
inline fn is_whole(f: const Forest&, t: u64) -> bool { has(f, t, WHOLE) || !is_fragile(f, t) }

// Whether a parent was made for this state. Balancing moves the parents in a
// repetition, which C does not take into account.
inline fn begins_in(f: const Forest&, t: u64, state: i64) -> bool {
    subtree_parse_state(f, t) == state || (has(f, t, WHOLE) && f.nodes[t >> 1].begin_state == state)
}

// A part of a repetition is a parent of parts itself or a single item. Most
// items have no parent of this kind, but lead to the same state as one.
fn is_part(f: const Forest&, lang: const language::Language&, t: u64, repetition: i64, state: i64, after: i64) -> bool {
    let symbol = subtree_symbol(f, t);
    symbol == repetition || language::next_state(lang, state, symbol) == after
}

fn joins_parts(f: const Forest&, lang: const language::Language&, t: u64) -> bool {
    if subtree_child_count(f, t) < 2 || has(f, t, VISIBLE) { return false; }
    let symbol = subtree_symbol(f, t);
    let begin: i64 = f.nodes[t >> 1].begin_state;
    let middle = language::next_state(lang, begin, symbol);
    joins_parts(f, lang, t, begin, middle, language::next_state(lang, middle, symbol))
}

// Whether a parent from the first state to the third joins two parts that
// meet in the second one.
fn joins_parts(f: const Forest&, lang: const language::Language&, t: u64, begin: i64, middle: i64, end: i64) -> bool {
    let children = subtree_children(f, t);
    if middle == 0 || children.len < 2 || has(f, t, VISIBLE) { return false; }
    for child in children[1..children.len-1] { if !has(f, child, EXTRA) { return false; } }
    let symbol = subtree_symbol(f, t);
    is_part(f, lang, children[0], symbol, begin, middle) && is_part(f, lang, children[children.len-1], symbol, middle, end)
}

// Whether a parent comes out the same if its children are reused one by one
// instead, and then reduced in the state `end`. It leads to the state `next`.
fn is_stable(f: const Forest&, lang: const language::Language&, t: u64, next: i64, end: i64) -> bool {
    let children = subtree_children(f, t);
    if children.len == 0 { return true; }
    let last = children[children.len-1];
    if !is_whole(f, children[0]) || !is_whole(f, last) { return false; }
    // The form of an error can depend on what is around it.
    if subtree_error_cost(f, t) > 0 && (joins_parts(f, lang, t) || any(children) { is_error(f, it) }) { return false; }
    // A token that was read for a state with other tokens is read again. So
    // the next token has to find the same ones before and after the
    // reduction, and the second part has to follow the first like any other.
    let mode = language::lex_mode_for_state(lang, next);
    if end != next && language::lex_mode_for_state(lang, end) != mode { return false; }
    let leaf_state = subtree_leaf_parse_state(f, last);
    (leaf_state != NO_STATE && language::lex_mode_for_state(lang, leaf_state) == mode) || !joins_parts(f, lang, t)
}

// Note where the parser began with a parent, and whether it may reuse it in
// spite of its flags.
fn mark_whole(f: Forest&, lang: const language::Language&, t: u64, begin: i64, next: i64, end: i64, whole: bool) {
    let n .= f.nodes[t >> 1];
    n.begin_state = begin as! u16;
    if whole && is_fragile(f, t) && is_stable(f, lang, t, next, end) { n.flags |= WHOLE; } else { n.flags &= ~WHOLE; }
}

// The states before and after the first three parts of a repetition.
struct PartStates { begin: i64, first: i64, second: i64, third: i64 }

fn part_states(lang: const language::Language&, symbol: i64, begin: i64) -> PartStates {
    let first = language::next_state(lang, begin, symbol);
    let second = language::next_state(lang, first, symbol);
    PartStates { begin: begin, first: first, second: second, third: language::next_state(lang, second, symbol) }
}

// Balancing has moved a child from the first of these parents to the second,
// which is the last child of the first now.
fn renew_parts(f: Forest&, lang: const language::Language&, first: u64, last: u64, states: PartStates) {
    summarize_children(f, lang, (last >> 1) as i64);
    summarize_children(f, lang, (first >> 1) as i64);
    // Other productions give aliases and fields to the children they had.
    let plain = f.nodes[first >> 1].production_id == 0 && f.nodes[last >> 1].production_id == 0;
    mark_whole(f, lang, last, states.first, states.second, states.third,
               plain && joins_parts(f, lang, last, states.first, states.second, states.third));
    mark_whole(f, lang, first, states.begin, states.first, states.second,
               plain && joins_parts(f, lang, first, states.begin, states.first, states.second));
}

// ---- balancing -----------------------------------------------------------

// Whether `t` is the next link in a left-recursive chain of repetitions.
fn is_chain_link(f: const Forest&, t: u64, symbol: i64) -> bool {
    if is_inline(t) { return false; }
    let n .= f.nodes[t >> 1];
    n.child_count >= 2 && n.refs == 1 && n.symbol == symbol
}

// Rotate a left-recursive chain `count` times to make it shallower. The
// rotated parents wait on `stack` until their children are final. With reused
// parts in it, the chain can end early. C then also moves the end of a single
// item, which can lose an alias.
fn compress(f: Forest&, lang: const language::Language&, t: u64, count: i64, reused: bool, stack: u64[>..<]&) {
    let base = stack.len;
    let symbol: i64 = f.nodes[t >> 1].symbol;
    var tree = t;
    for _ in count {
        let n .= f.nodes[tree >> 1];
        if n.refs > 1 || n.child_count < 2 { break; }
        let child_slot: i64 = n.children;
        let child = f.slots[child_slot];
        if !is_chain_link(f, child, symbol) { break; }
        let grandchild_slot: i64 = f.nodes[child >> 1].children;
        let grandchild = f.slots[grandchild_slot];
        if !is_chain_link(f, grandchild, symbol) || (reused && !joins_parts(f, lang, grandchild)) { break; }
        let g .= f.nodes[grandchild >> 1];
        let last_slot = g.children as i64+g.child_count-1;
        f.slots[child_slot] = grandchild;
        f.slots[grandchild_slot] = f.slots[last_slot];
        f.slots[last_slot] = child;
        stack.push(tree);
        tree = grandchild;
    }
    if stack.len == base { return; }
    // All links of the chain begin where it does.
    let states = part_states(lang, symbol, f.nodes[t >> 1].begin_state);
    while stack.len > base {
        tree = stack.pop();
        let child = subtree_child(f, tree, 0);
        let grandchild = subtree_child(f, child, subtree_child_count(f, child)-1);
        renew_parts(f, lang, child, grandchild, states);
        summarize_children(f, lang, (tree >> 1) as i64);
    }
}

// ---- comparing -----------------------------------------------------------

// A tree, or the repetition of the first of its parts up to `past`.
struct Compared { tree: u64, first: i64 = 0, past: i64 = 0 }

// Order two trees by symbol and child count, from the root down. A reused
// repetition counts as the chain that C has in its place.
fn compare_subtrees(f: const Forest&, lang: const language::Language&, left: u64, right: u64) -> i64 {
    var work: Compared[>..<] = [Compared { tree: left, .. }, Compared { tree: right, .. }];
    var parts: u64[>..<] = [];
    while work.len > 0 {
        let b = as_chain(f, lang, work.pop(), parts);
        let a = as_chain(f, lang, work.pop(), parts);
        var order = subtree_symbol(f, a.tree)-subtree_symbol(f, b.tree);
        let n = compared_count(f, a, parts);
        if order == 0 { order = n-compared_count(f, b, parts); }
        if order != 0 { return if order < 0 { -1 } else { 1 }; }
        for i in n {
            work.push(compared_child(f, a, n-1-i, parts));
            work.push(compared_child(f, b, n-1-i, parts));
        }
    }
    0
}

// List the parts of a repetition if its last part has parts itself.
fn as_chain(f: const Forest&, lang: const language::Language&, a: Compared, parts: u64[>..<]&) -> Compared {
    if a.past > a.first || subtree_child_count(f, a.tree) < 2 || !joins_parts(f, lang, a.tree) { return a; }
    let symbol = subtree_symbol(f, a.tree);
    let last = subtree_child(f, a.tree, subtree_child_count(f, a.tree)-1);
    if subtree_symbol(f, last) != symbol || !joins_parts(f, lang, last) { return a; }
    let first = parts.len;
    var open: u64[>..<] = [a.tree];
    while open.len > 0 {
        let t = open.pop();
        if subtree_symbol(f, t) != symbol || !joins_parts(f, lang, t) {
            parts.push(t);
            continue;
        }
        let n = subtree_child_count(f, t);
        for i in n { open.push(subtree_child(f, t, n-1-i)); }
    }
    Compared { tree: a.tree, first: first, past: parts.len }
}

// Where the last part begins, with the extras before it.
fn last_part(f: const Forest&, a: Compared, parts: const u64[>..<]&) -> i64 {
    var at = a.past-1;
    while has(f, parts[at-1], EXTRA) { at -= 1; }
    at
}

fn compared_count(f: const Forest&, a: Compared, parts: const u64[>..<]&) -> i64 {
    if a.past == a.first { return subtree_child_count(f, a.tree); }
    1+a.past-last_part(f, a, parts)
}

fn compared_child(f: const Forest&, a: Compared, i: i64, parts: const u64[>..<]&) -> Compared {
    if a.past == a.first { return Compared { tree: subtree_child(f, a.tree, i), .. }; }
    let at = last_part(f, a, parts);
    if i > 0 { return Compared { tree: parts[at+i-1], .. }; }
    if at-a.first == 1 { Compared { tree: parts[a.first], .. } }
    else { Compared { tree: a.tree, first: a.first, past: at } }
}
