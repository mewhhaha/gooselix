// How the parser gets past an error, from Tree-sitter's parser.c, see
// LICENSE-tree-sitter.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.lexer;
import tree_sitter.subtree;
import tree_sitter.stack;
import tree_sitter.parse_state;
import tree_sitter.tokens;
import tree_sitter.actions;

const MAX_SUMMARY_DEPTH = 16;

// Pop down to a state from before the error and wrap what was popped in an
// ERROR node.
fn recover_to_state(p: Parser&, version: i64, depth: i64, goal: i64) -> bool {
    pop_count(p.s, p.f, version, depth);
    var previous = NO_VERSION;
    for i in p.s.slices.len {
        let slice = p.s.slices[i];
        if slice.version == previous {
            release_popped(p, slice.first, slice.past);
            continue;
        }
        if stack_state(p.s, slice.version) != goal {
            halt(p.s, slice.version);
            release_popped(p, slice.first, slice.past);
            continue;
        }

        p.w.trees.clear();
        let error = pop_error(p.s, p.f, slice.version);
        if error != 0 {
            for j in subtree_child_count(p.f, error) {
                let child = subtree_child(p.f, error, j);
                retain(p.f, child);
                p.w.trees.push(child);
            }
            release(p.f, error);
        }
        p.w.trees.append(slice_subtrees(p.s, slice));
        var past = p.w.trees.len;
        while past > 0 && has(p.f, p.w.trees[past-1], EXTRA) { past -= 1; }
        if past > 0 {
            let t = new_node(p.f, p.lang, language::ERROR, p.w.trees[..past], 0);
            stack_push(p.s, p.f, slice.version, set_flag(p.f, t, EXTRA, true), false, goal);
        }
        for t in p.w.trees[past..] { stack_push(p.s, p.f, slice.version, t, false, goal); }
        previous = slice.version;
    }
    previous != NO_VERSION
}

// Look through the states from before the error for one in which the
// lookahead is valid.
fn recover_to_previous_state(p: Parser&, version: i64, lookahead: u64, count: i64) -> bool {
    let head = p.s.heads[version];
    let position = stack_position(p.s, version);
    let since_error = node_count_since_error(p.s, version);
    let cost = stack_error_cost(p.s, version);
    for i in head.summary..head.summary+head.summary_len {
        let entry = p.s.summaries[i];
        if entry.state == ERROR_STATE || entry.position.bytes == position.bytes { continue; }
        let depth = if since_error > 0 { entry.depth+1 } else { entry.depth };
        if version_exists_at(p.s, count, entry.state, position.bytes) { continue; }
        let new_cost = cost+(entry.depth as! u32)*COST_PER_SKIPPED_TREE+
            (position.bytes-entry.position.bytes)*COST_PER_SKIPPED_CHAR+
            (position.row-entry.position.row)*COST_PER_SKIPPED_LINE;
        if better_version_exists(p, version, false, new_cost) { return false; }
        if language::has_actions(p.lang, entry.state, subtree_symbol(p.f, lookahead)) &&
           recover_to_state(p, version, depth, entry.state) { return true; }
    }
    false
}

fn version_exists_at(s: const Stack&, count: i64, state: i64, byte: u32) -> bool {
    for i in count { if stack_state(s, i) == state && stack_position(s, i).bytes == byte { return true; } }
    false
}

// Go on from the error state. There are two ways, and both are tried:
// 1. Return to a state from before the error that accepts the lookahead.
// 2. Skip the lookahead, and stay in the error state.
fn recover(p: Parser&, version: i64, given: u64) {
    var lookahead = given;
    let previous_count = version_count(p.s);
    let since_error = node_count_since_error(p.s, version);
    let cost = stack_error_cost(p.s, version);
    let recovered = p.s.heads[version].summary_len > 0 && !is_error(p.f, lookahead) &&
        recover_to_previous_state(p, version, lookahead, previous_count);

    // Remove what failed attempts have left.
    var i = previous_count;
    while i < version_count(p.s) {
        if is_active(p.s, i) { i += 1; } else { remove_version(p.s, p.f, i); }
    }

    // At the end of the file wrap everything in an ERROR.
    if is_eof(p.f, lookahead) {
        stack_push(p.s, p.f, version, new_node(p.f, p.lang, language::ERROR, [], 0), false, 1);
        accept(p, version, lookahead);
        return;
    }

    let size = subtree_total_size(p.f, lookahead);
    let new_cost = cost+COST_PER_SKIPPED_TREE+size.bytes*COST_PER_SKIPPED_CHAR+size.row*COST_PER_SKIPPED_LINE;
    if (recovered && (version_count(p.s) > MAX_VERSIONS || has(p.f, lookahead, EXTERNAL_STATE_CHANGE))) ||
       better_version_exists(p, version, false, new_cost) {
        halt(p.s, version);
        release(p.f, lookahead);
        return;
    }
    if is_extra_token(p.lang, subtree_symbol(p.f, lookahead)) {
        lookahead = set_flag(p.f, make_mut(p.f, lookahead), EXTRA, true);
    }
    skip_token(p, version, lookahead, since_error > 0);
}

// Extra tokens do not count in the cost of an error.
fn is_extra_token(lang: const language::Language&, symbol: i64) -> bool {
    let entry = language::table_entry(lang, 1, symbol);
    let count = language::action_count(lang, entry);
    if count == 0 { return false; }
    let action = lang.parse_actions[entry+count];
    language::action_type(action) == language::SHIFT && language::shift_extra(action)
}

// Wrap the token in an ERROR, together with those skipped before it.
fn skip_token(p: Parser&, version: i64, lookahead: u64, extend: bool) {
    var error = new_node(p.f, p.lang, language::ERROR_REPEAT, [lookahead], 0);
    if extend { pop_count(p.s, p.f, version, 1); }
    // A damaged grammar can recover without an error to extend.
    if extend && p.s.slices.len > 0 {
        // If versions with different errors were merged, any one will do.
        let slice = p.s.slices[0];
        for other in p.s.slices[1..] { release_popped(p, other.first, other.past); }
        while version_count(p.s) > slice.version+1 { remove_version(p.s, p.f, slice.version+1); }
        renumber_version(p.s, p.f, slice.version, version);
        p.w.trees.clear();
        p.w.trees.append(slice_subtrees(p.s, slice));
        p.w.trees.push(error);
        error = new_node(p.f, p.lang, language::ERROR_REPEAT, p.w.trees, 0);
    }
    stack_push(p.s, p.f, version, error, false, ERROR_STATE);
    if has(p.f, lookahead, EXTERNAL_TOKENS) {
        set_last_external_token(p.s, p.f, version, last_external_token(p.f, lookahead));
    }
}

// Enter the error state. A single missing token is inserted if that lets a
// version go on.
fn handle_error(p: Parser&, version: i64, given: u64) {
    var lookahead = given;
    let previous_count = version_count(p.s);
    all_potential_reductions(p, version, 0);
    let count = version_count(p.s);
    let position = stack_position(p.s, version);

    var inserted = false;
    var v = version;
    while v < count {
        if !inserted { inserted = insert_missing_token(p, v, position, lookahead); }
        stack_push(p.s, p.f, v, 0, false, ERROR_STATE);
        v = if v == version { previous_count } else { v+1 };
    }
    for _ in previous_count..count { merge_versions(p.s, p.f, version, previous_count); }
    record_summary(p.s, p.f, version, MAX_SUMMARY_DEPTH);

    // Deal with the current lookahead at once, so that the tree accounts
    // for how far the lexer has read to recognize it.
    if subtree_child_count(p.f, lookahead) > 0 { lookahead = breakdown_lookahead(p, lookahead) { !begins_in(p.f, it, ERROR_STATE) }; }
    recover(p, version, lookahead);
}

fn insert_missing_token(p: Parser&, version: i64, position: Length, lookahead: u64) -> bool {
    let state = stack_state(p.s, version);
    let leaf_symbol = subtree_leaf_symbol(p.f, lookahead);
    for symbol in 1..p.lang.token_count {
        let next = language::next_state(p.lang, state, symbol);
        if next == 0 || next == state || !language::has_reduce_action(p.lang, next, leaf_symbol) { continue; }
        // Outside of the included ranges the token belongs at the start of
        // the next one.
        lexer_reset(p.lexer, position);
        mark_end(p.lexer);
        let padding = length_sub(p.lexer.token_end, position);
        let lookahead_bytes = subtree_total_bytes(p.f, lookahead)+subtree_lookahead_bytes(p.f, lookahead);
        let copy = copy_version(p.s, p.f, version);
        let size = Length {};
        let missing = new_leaf(p.f, p.lang, symbol, padding, size, lookahead_bytes, 0, MISSING);
        stack_push(p.s, p.f, copy, missing, false, next);
        if all_potential_reductions(p, copy, leaf_symbol) { return true; }
    }
    false
}
