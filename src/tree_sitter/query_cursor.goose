// The cursor of tree-sitter/lib/src/query.c. It walks a tree once and
// advances every partial match at each visible node.
namespace query;

import std;
import tree_sitter.cursor;
import tree_sitter.query;
import tree_sitter.query_state;

const NO_OFFSET = 0x1_0000_0000;
const CHECK_INTERVAL = 1024;

// Start over at a node. The ranges, limits and deadline stay in force.
fn begin(c: QueryCursor&, node: sitter::Node) {
    c.states.clear();
    c.finished.clear();
    c.heap = 0;
    sitter::cursor_reset(c.tree, node);
    reset_captures(c);
    c.depth = 0;
    c.next_id = 0;
    c.next_order = 0;
    c.operations = 0;
    c.on_visible = true;
    c.ascending = false;
    c.halted = false;
    c.exceeded_limit = false;
    c.timed_out = false;
    c.fertile = 0;
    c.only.clear();
}

// An end of zero means no limit.
fn set_byte_range(range: sitter::Range&, start: i64, end: i64) -> bool {
    let past = if end == 0 { sitter::MAX_BYTE } else { end };
    if start > past { return false; }
    range.start_byte = start as u32;
    range.end_byte = past as u32;
    true
}

fn set_point_range(range: sitter::Range&, start: sitter::Point, end: sitter::Point) -> bool {
    let limit = whole().end;
    let past = if end.row == 0 && end.column == 0 { limit } else { end };
    if sitter::point_lt(past, start) { return false; }
    range.start = start;
    range.end = past;
    true
}

fn node_range(f: const sitter::Forest&, node: sitter::Node) -> sitter::Range {
    let end = sitter::node_end_position(f, node);
    sitter::Range {
        start_byte: node.position.bytes, end_byte: end.bytes,
        start: sitter::extent(node.position), end: sitter::extent(end),
    }
}

fn intersects(a: sitter::Range, b: sitter::Range) -> bool {
    if a.start_byte >= b.end_byte || !sitter::point_lt(a.start, b.end) { return false; }
    let empty = a.start_byte == a.end_byte;
    (a.end_byte > b.start_byte || (empty && a.end_byte == b.start_byte)) &&
    (sitter::point_lt(b.start, a.end) || (empty && a.end == b.start))
}

// Whether a range touches the included range, and one of the windows in it.
fn in_windows(c: const QueryCursor&, range: sitter::Range) -> bool {
    intersects(range, c.included) && (c.windows.len == 0 || touches(range, c.windows))
}

// Whether a range touches one of several, which are sorted and disjoint.
fn touches(range: sitter::Range, others: const sitter::Range[:]) -> bool {
    var a = 0;
    var b = others.len;
    while a < b {
        let mid = (a + b) / 2;
        if others[mid].end_byte < range.start_byte { a = mid + 1; } else { b = mid; }
    }
    while a < others.len && others[a].start_byte <= range.end_byte {
        if intersects(range, others[a]) { return true; }
        a += 1;
    }
    false
}

fn within(a: sitter::Range, b: sitter::Range) -> bool {
    a.start_byte >= b.start_byte && a.end_byte <= b.end_byte &&
    sitter::point_lte(b.start, a.start) && sitter::point_lte(a.end, b.end)
}

fn ends_before(f: const sitter::Forest&, node: sitter::Node, range: sitter::Range) -> bool {
    let end = sitter::node_end_position(f, node);
    end.bytes <= range.start_byte || sitter::point_lte(sitter::extent(end), range.start)
}

fn starts_after(node: sitter::Node, range: sitter::Range) -> bool {
    node.position.bytes >= range.end_byte || sitter::point_lte(range.end, sitter::extent(node.position))
}

// ---- finished states -----------------------------------------------------

// Order by the next capture's position, then pattern, then discovery.
fn precedes(c: const QueryCursor&, i: i64, j: i64) -> bool {
    let a .= c.finished[i];
    let b .= c.finished[j];
    let left = captured(c, a.list);
    let right = captured(c, b.list);
    if a.consumed >= left.len { return false; }
    if b.consumed >= right.len { return true; }
    let x = sitter::node_start(left[a.consumed].node);
    let y = sitter::node_start(right[b.consumed].node);
    if x != y { return x < y; }
    if a.pattern != b.pattern { return a.pattern < b.pattern; }
    a.order < b.order
}

fn swap_finished(c: QueryCursor&, i: i64, j: i64) {
    let state = c.finished[i];
    c.finished[i] = c.finished[j];
    c.finished[j] = state;
}

fn sift_down(c: QueryCursor&, start: i64) {
    var at = start;
    loop {
        var first = at;
        for child in at * 2 + 1..min(at * 2 + 3, c.finished.len) {
            if precedes(c, child, first) { first = child; }
        }
        if first == at { return; }
        swap_finished(c, at, first);
        at = first;
    }
}

fn sift_up(c: QueryCursor&, start: i64) {
    var at = start;
    while at > 0 && precedes(c, at, (at - 1) / 2) {
        swap_finished(c, at, (at - 1) / 2);
        at = (at - 1) / 2;
    }
}

fn heapify(c: QueryCursor&) {
    while c.heap < c.finished.len {
        sift_up(c, c.heap);
        c.heap += 1;
    }
}

fn erase(states: QueryState[>..]&, at: i64) {
    states[at..states.len - 1].move_from(states[at + 1..]);
    states.pop_n(1);
}

// Remove a finished state from the heap, or from the list if none is kept.
fn erase_finished(c: QueryCursor&, at: i64) {
    if c.heap == 0 { erase(c.finished, at); return; }
    let last = c.finished.pop();
    c.heap = c.finished.len;
    if at == c.finished.len { return; }
    c.finished[at] = last;
    if at > 0 && precedes(c, at, (at - 1) / 2) { sift_up(c, at); } else { sift_down(c, at); }
}

fn finish(c: QueryCursor&, state: QueryState) {
    c.finished.push(state);
    c.finished[c.finished.len - 1].order = c.next_order as! u32;
    c.next_order += 1;
}

// ---- states in progress --------------------------------------------------

struct Pending { state: i64 = -1, byte: i64 = NO_OFFSET, pattern: i64 = NO_OFFSET, definite: bool = false }

// Find the earliest capture that no caller has seen yet. A search for a
// victim leaves out matches that can no longer fail.
fn first_pending(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, victim: bool) -> Pending {
    var found = Pending {};
    for &state, i in c.states {
        if state.dead { continue; }
        let captures = captured(c, state.list);
        while state.consumed < captures.len && ends_before(f, captures[state.consumed].node, c.included) {
            state.consumed += 1;
        }
        if state.consumed >= captures.len { continue; }
        let byte = sitter::node_start(captures[state.consumed].node);
        if found.state >= 0 && (byte > found.byte || (byte == found.byte && state.pattern >= found.pattern)) { continue; }
        let step .= q.steps[state.step];
        let guaranteed = has(step, STEP_ROOT_GUARANTEED);
        if victim && guaranteed { continue; }
        // The next node could still turn out not to be the required one.
        found = Pending { state: i, byte: byte, pattern: state.pattern, definite: guaranteed && !has(step, STEP_IMMEDIATE) };
    }
    found
}

fn compare_nodes(f: const sitter::Forest&, left: sitter::Node, right: sitter::Node) -> i64 {
    if left.id == right.id { return 0; }
    let a = sitter::node_start(left);
    let b = sitter::node_start(right);
    if a != b { return if a < b { -1 } else { 1 }; }
    // A longer node encloses the other, so it comes first.
    let c = sitter::node_end(f, left);
    let d = sitter::node_end(f, right);
    if c == d { 0 } else if c > d { -1 } else { 1 }
}

// Report whether each list has every capture of the other one.
fn compare_captures(f: const sitter::Forest&, left: const Capture[:], right: const Capture[:]) -> bool, bool {
    var covers = true;
    var covered = true;
    var i = 0;
    var j = 0;
    while i < left.len && j < right.len && (covers || covered) {
        if left[i].node.id == right[j].node.id && left[i].index == right[j].index { i += 1; j += 1; continue; }
        let order = compare_nodes(f, left[i].node, right[j].node);
        if order <= 0 { covered = false; i += 1; }
        if order >= 0 { covers = false; j += 1; }
    }
    return covers && j == right.len, covered && i == left.len;
}

// A pattern of optional nodes only can start at its end. The unsigned
// arithmetic of the original puts it one level down, where it finishes at
// once with no captures.
fn start_depth(c: const QueryCursor&, depth: i64) -> i64 { (c.depth - depth) & 0xffffffff }

// Keep the states sorted by start depth and pattern. Usually the new state
// already belongs at the end.
fn add_state(c: QueryCursor&, q: const Query&, entry: PatternEntry) {
    let depth: i64 = q.steps[entry.step].depth;
    let start = start_depth(c, depth);
    var at = c.states.len;
    while at > 0 {
        let before .= c.states[at - 1];
        if before.start_depth < start { break; }
        if before.start_depth == start {
            // The longest match would remove a duplicate at once.
            if before.pattern == entry.pattern && before.step == entry.step { return; }
            if before.pattern <= entry.pattern { break; }
        }
        at -= 1;
    }
    insert_state(c, at, QueryState { start_depth: (start & 0xffff) as u16, step: entry.step, pattern: entry.pattern, needs_parent: depth == 1, .. });
}

fn insert_state(c: QueryCursor&, at: i64, state: QueryState) {
    c.states.push(state);
    if at == c.states.len - 1 { return; }
    c.states[at + 1..].move_from(c.states[at..c.states.len - 1]);
    c.states[at] = state;
}

// Get a capture list. When all are in use, the state with the earliest
// pending capture loses its own, unless it is the one to keep.
fn acquire_or_steal(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, keep: i64) -> i64 {
    let id = acquire(c);
    if id != NO_LIST { return id; }
    c.exceeded_limit = true;
    let victim = first_pending(c, q, f, true).state;
    if victim < 0 || victim == keep { return NO_LIST; }
    let list = c.states[victim].list;
    c.states[victim].list = NO_LIST;
    c.states[victim].dead = true;
    c.lists[list].len = 0;
    list
}

fn capture_node(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, at: i64, step: const QueryStep&, node: sitter::Node) {
    if c.states[at].dead { return; }
    if c.states[at].list == NO_LIST { c.states[at].list = acquire_or_steal(c, q, f, -1) as! i32; }
    let list = c.states[at].list;
    if list == NO_LIST { c.states[at].dead = true; return; }
    for id in step.captures {
        if id == NONE { break; }
        capture(c, list, Capture { node: node, index: id });
    }
}

// Insert a copy of a state behind it.
fn copy_state(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, at: i64) -> bool {
    var copy = c.states[at];
    if copy.list != NO_LIST {
        let list = acquire_or_steal(c, q, f, at);
        if list == NO_LIST { return false; }
        copy_captures(c, list, copy.list);
        copy.list = list as! i32;
    }
    insert_state(c, at + 1, copy);
    true
}

fn drop_state(c: QueryCursor&, at: i64) {
    release(c, c.states[at].list);
    erase(c.states, at);
}

// ---- walking the tree ----------------------------------------------------

fn is_repetition(f: const sitter::Forest&, subtree: u64) -> bool {
    sitter::subtree_child_count(f, subtree) > 0 && !sitter::has(f, subtree, sitter::VISIBLE | sitter::NAMED)
}

// Whether the query has already looked for the start of a pattern below this
// node, and found none.
fn is_barren(c: const QueryCursor&, f: const sitter::Forest&, subtree: u64) -> bool {
    c.fertile != 0 && !sitter::is_inline(subtree) && sitter::subtree_flags(f, subtree) & c.fertile == 0
}

fn should_descend(c: const QueryCursor&, q: const Query&, f: const sitter::Forest&, in_range: bool) -> bool {
    let subtree = sitter::cursor_subtree(c.tree);
    let barren = is_barren(c, f, subtree);
    if in_range && c.depth < c.max_start_depth && !barren { return true; }
    // A match in progress may continue further down.
    for &state in c.states {
        let depth: i64 = q.steps[state.step].depth;
        if depth != PATTERN_DONE && state.start_depth + depth > c.depth { return true; }
    }
    if barren || c.depth >= c.max_start_depth || c.on_visible { return false; }
    // The roots of one pattern can lie in a hidden node and beside it. A
    // repetition outside the range can have very many children, so enter it
    // only if such a pattern can match inside.
    if !is_repetition(f, subtree) { return true; }
    contains(q.rootless_repeats, sitter::subtree_symbol(f, subtree) as u16)
}

// After leaving a node, no state can match anything else inside it.
fn leave_node(c: QueryCursor&, q: const Query&) -> bool {
    var matched = false;
    var keep = 0;
    for i in c.states.len {
        let state = c.states[i];
        let depth: i64 = q.steps[state.step].depth;
        if depth == PATTERN_DONE && (state.start_depth > c.depth || c.depth == 0) {
            // It only waited for a longer match.
            finish(c, state);
            matched = true;
        } else if depth != PATTERN_DONE && state.start_depth + depth > c.depth {
            release(c, state.list);
        } else {
            c.states[keep] = state;
            keep += 1;
        }
    }
    c.states.pop_n(c.states.len - keep);
    matched
}

fn go_on(c: QueryCursor&, f: const sitter::Forest&, lang: const language::Language&) {
    let step = sitter::cursor_next_sibling_step(f, lang, c.tree);
    if step == sitter::STEP_NONE {
        if sitter::cursor_parent(f, lang, c.tree) { c.depth -= 1; } else { c.halted = true; }
        return;
    }
    let visible = step == sitter::STEP_VISIBLE;
    if visible && !c.on_visible { c.depth += 1; }
    if !visible && c.on_visible { c.depth -= 1; }
    c.on_visible = visible;
    c.ascending = false;
}

// What the patterns can ask about the current node.
struct Visit {
    node: sitter::Node,
    symbol: i64,
    named: bool,
    missing: bool,
    can_start: bool,                // a pattern with a single root
    status: sitter::CursorStatus = sitter::CursorStatus {},
}

// Start the patterns that begin with this symbol, from an index in the map.
fn start_patterns(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&,
                  visit: const Visit&, first: i64) {
    if visit.symbol != language::ERROR {
        for entry in q.pattern_map[..q.wildcard_roots] { start_pattern(c, q, f, lang, visit, entry); }
    }
    for entry in q.pattern_map[first..] {
        if q.steps[entry.step].symbol != visit.symbol { break; }
        start_pattern(c, q, f, lang, visit, entry);
    }
}

// A pattern without a single root starts only if the parent is in range and
// no error.
fn siblings_allowed(c: const QueryCursor&, f: const sitter::Forest&, lang: const language::Language&) -> bool {
    let parent = sitter::cursor_parent_node(f, lang, c.tree);
    if sitter::is_null(parent) { return c.searched.len == 0; }
    let range = node_range(f, parent);
    in_windows(c, range) && !touches(range, c.searched) && sitter::node_symbol(f, lang, parent) != language::ERROR
}

fn start_pattern(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&,
                 visit: const Visit&, entry: PatternEntry) {
    if c.only.len > 0 && !c.only[entry.pattern] { return; }
    let step .= q.steps[entry.step];
    if !(if entry.rooted { visit.can_start } else { siblings_allowed(c, f, lang) }) { return; }
    if step.field != 0 && step.field != visit.status.field { return; }
    if step.symbol == WILDCARD && step.supertype != 0 && visit.status.supertypes.len == 0 { return; }
    if start_depth(c, step.depth) <= c.max_start_depth { add_state(c, q, entry); }
}

fn lacks_fields(q: const Query&, f: const sitter::Forest&, lang: const language::Language&, step: const QueryStep&, node: sitter::Node) -> bool {
    if step.negated_fields == 0 { return true; }
    for field in q.negated_fields[step.negated_fields..] {
        if field == 0 { break; }
        if !sitter::is_null(sitter::node_child_by_field_id(f, lang, node, field)) { return false; }
    }
    true
}

fn step_matches(q: const Query&, f: const sitter::Forest&, lang: const language::Language&, step: const QueryStep&, visit: const Visit&) -> bool {
    if has(step, STEP_MISSING) && !visit.missing { return false; }
    if step.symbol != WILDCARD { if step.symbol != visit.symbol { return false; } }
    else if !has(step, STEP_MISSING) &&
            (visit.symbol == language::ERROR || (has(step, STEP_NAMED) && !visit.named)) { return false; }
    if has(step, STEP_LAST_CHILD) && visit.status.has_later_named_siblings { return false; }
    if step.supertype != 0 && !contains(visit.status.supertypes[..], step.supertype) { return false; }
    if step.field != 0 && step.field != visit.status.field { return false; }
    lacks_fields(q, f, lang, step, visit.node)
}

fn fallible(q: const Query&, at: i64) -> bool {
    let step .= q.steps[at];
    let next .= q.steps[at + 1];
    next.depth != PATTERN_DONE && next.depth > step.depth &&
    (!has(next, STEP_PARENT_GUARANTEED) || step.symbol == WILDCARD)
}

// The pattern map skipped a wildcard root. Require the parent and capture
// it on behalf of that step.
fn capture_parent(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&, at: i64) {
    let parent = sitter::cursor_parent_node(f, lang, c.tree);
    if sitter::is_null(parent) { c.states[at].dead = true; return; }
    c.states[at].needs_parent = false;
    var step = c.states[at].step - 1;
    while has(q.steps[step], STEP_DEAD_END) || has(q.steps[step], STEP_PASS_THROUGH) || q.steps[step].depth > 0 { step -= 1; }
    if q.steps[step].captures[0] != NONE { capture_node(c, q, f, at, q.steps[step], parent); }
}

// Advance the state at an index by the current node. Return the index of
// the next state to look at. A definite step ends the search when asked to.
fn advance_state(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&,
                 at: i64, visit: const Visit&, definite: bool&) -> i64 {
    c.states[at].has_alternatives = false;
    let step .= q.steps[c.states[at].step];
    if c.states[at].start_depth as i64 + step.depth != c.depth { return at + 1; }
    let later = visit.status.has_later_siblings &&
        !((has(step, STEP_IMMEDIATE) && visit.named) || c.states[at].seeking_immediate) &&
        !(step.field != 0 && step.field == visit.status.field && !visit.status.can_have_later_siblings_with_this_field);
    if !step_matches(q, f, lang, step, visit) {
        if later { return at + 1; }
        drop_state(c, at);
        return at;
    }
    var end = at + 1;
    // Keep a state that skips this node to match a later sibling instead.
    if later && (has(step, STEP_CAPTURES) || fallible(q, c.states[at].step)) && copy_state(c, q, f, at) { end += 1; }
    if c.states[at].needs_parent { capture_parent(c, q, f, lang, at); }
    if step.captures[0] != NONE { capture_node(c, q, f, at, step, visit.node); }
    // Return past the copy like the original, or to it without one.
    if c.states[at].dead { erase(c.states, at); return end - 1; }

    c.states[at].step += 1;
    let next .= q.steps[c.states[at].step];
    // An anchor usually ignores anonymous nodes, but not after "_".
    c.states[at].seeking_immediate = step.symbol == WILDCARD && !has(step, STEP_NAMED) && has(next, STEP_IMMEDIATE);
    if has(next, STEP_ROOT_GUARANTEED) { definite = true; }
    follow_alternatives(c, q, f, at, end)
}

// Split a state for every alternative of its next step. Copies directly
// follow it. Return the index behind all of them and `end`.
fn follow_alternatives(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, first: i64, end: i64) -> i64 {
    var past = first + 1;
    var all = end;
    var at = first;
    while at < past {
        let step .= q.steps[c.states[at].step];
        if step.alternative == NONE { at += 1; continue; }
        if has(step, STEP_DEAD_END) { c.states[at].step = step.alternative; continue; }
        let pass_through = has(step, STEP_PASS_THROUGH);
        if pass_through { c.states[at].step += 1; }
        if copy_state(c, q, f, at) {
            past += 1;
            all += 1;
            c.states[at + 1].step = step.alternative;
            if pass_through { c.states[at + 1].seeking_immediate = true; }
        }
        if !pass_through { at += 1; }
    }
    all
}

// Of several states of one pattern and root, only the longest match counts.
// Return whether the state at an index was removed.
fn prune_shorter(c: QueryCursor&, f: const sitter::Forest&, at: i64) -> bool {
    var k = at + 1;
    while k < c.states.len {
        if c.states[k].start_depth != c.states[at].start_depth || c.states[k].pattern != c.states[at].pattern { break; }
        let covers, covered = compare_captures(f, captured(c, c.states[at].list), captured(c, c.states[k].list));
        let same_step = c.states[at].step == c.states[k].step;
        if covers {
            if same_step { drop_state(c, k); continue; }
            c.states[k].has_alternatives = true;
        }
        if covered {
            if same_step { drop_state(c, at); return true; }
            c.states[at].has_alternatives = true;
        }
        k += 1;
    }
    false
}

fn collect_finished(c: QueryCursor&, q: const Query&, f: const sitter::Forest&) -> bool {
    var matched = false;
    var at = 0;
    while at < c.states.len {
        if c.states[at].dead { erase(c.states, at); continue; }
        if prune_shorter(c, f, at) { continue; }
        if q.steps[c.states[at].step].depth == PATTERN_DONE && !c.states[at].has_alternatives {
            finish(c, c.states[at]);
            erase(c.states, at);
            matched = true;
            continue;
        }
        at += 1;
    }
    matched
}

fn parent_in_range(c: const QueryCursor&, f: const sitter::Forest&, lang: const language::Language&) -> bool {
    let parent = sitter::cursor_parent_node(f, lang, c.tree);
    sitter::is_null(parent) || in_windows(c, node_range(f, parent))
}

// Whether an earlier search of other windows has started the patterns at the
// current node.
fn was_searched(c: const QueryCursor&, f: const sitter::Forest&, lang: const language::Language&, range: sitter::Range) -> bool {
    if c.searched.len == 0 || !touches(range, c.searched) { return false; }
    if range.start_byte < range.end_byte { return true; }
    let parent = sitter::cursor_parent_node(f, lang, c.tree);
    sitter::is_null(parent) || touches(node_range(f, parent), c.searched)
}

fn enter_node(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&, stop_on_definite: bool) -> bool {
    let node = sitter::cursor_node(f, lang, c.tree);
    let range = node_range(f, node);
    // Only an empty node can touch the range without its parent.
    let in_range = in_windows(c, range) &&
        (range.start_byte < range.end_byte || parent_in_range(c, f, lang));
    var matched = false;
    if c.on_visible && within(range, c.containing) {
        let symbol = sitter::node_symbol(f, lang, node);
        let first, found = search_patterns(q, symbol);
        if c.states.len > 0 || found || q.wildcard_roots > 0 {
            var visit = Visit {
                node: node, symbol: symbol, named: sitter::node_is_named(f, lang, node),
                missing: sitter::node_is_missing(f, node), can_start: in_range && !was_searched(c, f, lang, range), ..
            };
            sitter::cursor_status(f, lang, c.tree, visit.status);
            start_patterns(c, q, f, lang, visit, if found { first } else { q.pattern_map.len });
            var definite = false;
            var at = 0;
            while at < c.states.len { at = advance_state(c, q, f, lang, at, visit, definite); }
            matched = collect_finished(c, q, f) || (stop_on_definite && definite);
        }
    }
    if intersects(range, c.containing) && should_descend(c, q, f, in_range) {
        let step = sitter::cursor_first_child_step(f, lang, c.tree);
        if step != sitter::STEP_NONE {
            c.on_visible = step == sitter::STEP_VISIBLE;
            if c.on_visible { c.depth += 1; }
            return matched;
        }
    }
    c.ascending = true;
    matched
}

// Continue the walk until a pattern finishes, or can no longer fail if the
// caller wants captures early.
fn walk(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&, stop_on_definite: bool) -> bool {
    var matched = false;
    loop {
        if c.halted {
            for &state in c.states { release(c, state.list); }
            c.states.clear();
        }
        if matched || c.halted { return matched; }
        c.operations += 1;
        if c.operations == CHECK_INTERVAL {
            c.operations = 0;
            if clock_ns() >= c.deadline { c.timed_out = true; return false; }
        }
        if c.ascending {
            if c.on_visible { matched = leave_node(c, q); }
            go_on(c, f, lang);
        } else { matched = enter_node(c, q, f, lang, stop_on_definite); }
    }
}

// ---- results -------------------------------------------------------------

fn identify(c: QueryCursor&, state: QueryState&) {
    if state.id == NO_ID { state.id = c.next_id as! u32; c.next_id += 1; }
}

// Read a match's captures with captured(c, match.list) before the next
// call, which can reuse the list.
struct Match { id: i64 = 0, pattern: i64 = 0, list: i64 = NO_LIST, selected: i64 = 0 }

fn next_match(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&, out: Match&) -> bool {
    if c.finished.len == 0 && !walk(c, q, f, lang, false) { return false; }
    if c.heap > 0 { heapify(c); }
    var at = 0;
    if c.heap > 0 {
        for i in 1..c.finished.len { if c.finished[i].order < c.finished[at].order { at = i; } }
    }
    identify(c, c.finished[at]);
    let state = c.finished[at];
    out = Match { id: state.id, pattern: state.pattern, list: state.list, selected: 0 };
    release(c, state.list);
    erase_finished(c, at);
    true
}

// Forget a match, finished or not, so that it returns no more captures.
fn remove_match(c: QueryCursor&, id: i64) {
    if c.heap > 0 { heapify(c); }
    for i in c.finished.len {
        if c.finished[i].id != id { continue; }
        release(c, c.finished[i].list);
        erase_finished(c, i);
        return;
    }
    for i in c.states.len { if c.states[i].id == id { drop_state(c, i); return; } }
}

// Drop used up states and captures outside of the range from the heap's
// root. Report whether a capture is left there.
fn settle_first(c: QueryCursor&, f: const sitter::Forest&) -> bool {
    while c.finished.len > 0 {
        let state = c.finished[0];
        let captures = captured(c, state.list);
        if state.consumed >= captures.len {
            release(c, state.list);
            erase_finished(c, 0);
            continue;
        }
        let node = captures[state.consumed].node;
        if !ends_before(f, node, c.included) && !starts_after(node, c.included) { return true; }
        c.finished[0].consumed += 1;
        sift_down(c, 0);
    }
    false
}

fn take_capture(c: QueryCursor&, state: QueryState&, out: Match&) {
    identify(c, state);
    out = Match { id: state.id, pattern: state.pattern, list: state.list, selected: state.consumed };
    state.consumed += 1;
}

// Return captures in the order of the document, although patterns overlap
// and finish out of order. Wait until a finished or certain match has a
// capture that precedes those of all others.
fn next_capture(c: QueryCursor&, q: const Query&, f: const sitter::Forest&, lang: const language::Language&, out: Match&) -> bool {
    loop {
        heapify(c);
        let pending = first_pending(c, q, f, false);
        var use_finished = false;
        if settle_first(c, f) {
            let state .= c.finished[0];
            let byte = sitter::node_start(captured(c, state.list)[state.consumed].node);
            use_finished = byte < pending.byte || (byte == pending.byte && state.pattern < pending.pattern);
        }
        if use_finished || (pending.state >= 0 && pending.definite) {
            if !use_finished { take_capture(c, c.states[pending.state], out); return true; }
            take_capture(c, c.finished[0], out);
            sift_down(c, 0);
            return true;
        }
        if exhausted(c) && pending.state >= 0 { drop_state(c, pending.state); }
        if !walk(c, q, f, lang, true) && c.finished.len == 0 { return false; }
    }
}
