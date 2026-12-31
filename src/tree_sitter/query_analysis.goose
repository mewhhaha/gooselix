// The analysis part of tree-sitter/lib/src/query.c. It walks the parse
// table to reject patterns that can never match and to find the steps at
// which a match can no longer fail.
namespace query;

import std;
import tree_sitter.language;
import tree_sitter.query_parse;
import tree_sitter.query_subgraph;

const MAX_DEPTH = 8;
const MAX_ITERATIONS = 256;

// The walk is inside nested, partly built nodes. A frame packs child index,
// parent symbol, parse state and field from high to low bits, so that whole
// frames compare in the original's order. The lowest bit marks a node
// without further children and takes no part in comparisons.
struct WalkState {
    stack: u64[MAX_DEPTH] = [0; MAX_DEPTH],
    depth: i64 = 0,
    step: i64 = 0,
    root: i64 = 0,
}

fn frame(child: i64, symbol: i64, state: i64, field: i64) -> u64 {
    (child as u64) << 48 | (symbol as u64) << 32 | (state as u64) << 16 | (field as u64) << 1
}
fn frame_child(f: u64) -> i64 { (f >> 48) as i64 }
fn frame_symbol(f: u64) -> i64 { ((f >> 32) & 0xffff) as i64 }
fn frame_state(f: u64) -> i64 { ((f >> 16) & 0xffff) as i64 }
fn frame_field(f: u64) -> i64 { ((f >> 1) & 0x7fff) as i64 }

fn top(state: const WalkState&) -> i64 { max(state.depth - 1, 0) }

// This is no total order. Keep the operands and searches of the original,
// because the sets depend on them.
fn compare_states(a: const WalkState&, b: const WalkState&) -> i64 {
    if a.depth < b.depth { return 1; }
    for i in a.depth {
        if i >= b.depth { return -1; }
        let left = a.stack[i] >> 1;
        let right = b.stack[i] >> 1;
        if left != right { return if left < right { -1 } else { 1 }; }
    }
    if a.step == b.step { return 0; }
    if a.step < b.step { -1 } else { 1 }
}

fn recursion_depth(state: const WalkState&) -> i64 {
    var result = 0;
    for i in state.depth {
        let symbol = frame_symbol(state.stack[i]);
        for j in i { if frame_symbol(state.stack[j]) == symbol { result += 1; break; } }
    }
    result
}

fn has_supertype(state: const WalkState&, symbol: i64) -> bool {
    for i in state.depth { if frame_symbol(state.stack[i]) == symbol { return true; } }
    false
}

// A child that the parse table allows next, in a production of the parent.
// `visible` is the symbol it shows, or zero.
struct Move { node: u64, symbol: u16, target: u16, visible: u16, field: u16 }

const MAX_MOVES = 1048576;

// States live in a pool. A set holds their numbers in sorted order.
// A symbol after which the parse table goes from one state to another. An
// extra stays in its state.
struct Transition { symbol: u16, target: u16, extra: bool }

struct MoveSet { key: u64 = 0, moves: Extent = Extent {} }

root struct Walk {
    pool: WalkState[>..] = [],
    unused: u32[>..] = [],
    current: u32[>..] = [],
    next: u32[>..] = [],
    deeper: u32[>..] = [],
    final_steps: u16[>..] = [],
    finished_parents: u16[>..] = [],
    // The moves by graph, parse state and child index. Most patterns of a
    // query walk the same parts of the grammar.
    moves: Move[>..] = [],
    known: MoveSet[>..] = [],
    known_count: i64 = 0,
    transitions: Transition[>..] = [],
    transitions_of: Extent[>..] = [],
    aborted: bool = false,
}

fn empty(w: Walk&, set: u32[>..]&) {
    w.unused.append(set);
    set.clear();
}

fn add_state(w: Walk&, set: u32[>..]&, state: const WalkState&) {
    if w.unused.len == 0 {
        w.unused.push(w.pool.len as u32);
        w.pool.push(state);
    }
    let id = w.unused.pop();
    w.pool[id] = state;
    set.push(id);
}

fn insert_state(w: Walk&, set: u32[>..]&, state: const WalkState&) {
    var at = 0;
    var size = set.len;
    if size > 0 {
        while size > 1 {
            let half = size / 2;
            if compare_states(w.pool[set[at + half]], state) <= 0 { at += half; }
            size -= half;
        }
        let order = compare_states(w.pool[set[at]], state);
        if order == 0 { return; }
        if order < 0 { at += 1; }
    }
    add_state(w, set, state);
    let id = set[set.len - 1];
    set[at + 1..].move_from(set[at..set.len - 1]);
    set[at] = id;
}

fn insert_sorted(set: u16[>..]&, value: i64) {
    var at = set.len;
    while at > 0 && set[at - 1] > value { at -= 1; }
    if at > 0 && set[at - 1] == value { return; }
    insert_at(set, at, value as u16);
}

// Track every sequence of children that the grammar allows at the current
// step, until each has failed, left the pattern or finished it.
fn walk_patterns(b: const QueryBuilder&, lang: const language::Language&, graphs: const Subgraphs&, w: Walk&) {
    var depth_limit = 0;
    var progress = 0;
    var current .= w.current;
    var next .= w.next;
    var deeper .= w.deeper;
    w.final_steps.clear();
    w.finished_parents.clear();
    for iteration in 0..MAX_ITERATIONS + 1 {
        if iteration == MAX_ITERATIONS { w.aborted = true; break; }
        // Go one recursion deeper once the current limit yields nothing
        // else, but only while that led to progress.
        if current.len == 0 {
            if deeper.len == 0 || w.final_steps.len <= progress { break; }
            progress = w.final_steps.len;
            depth_limit += 1;
            let swap .= current;
            current .= deeper;
            deeper .= swap;
            continue;
        }
        empty(w, next);
        var j = 0;
        while j < current.len {
            let state = w.pool[current[j]];
            // Advance the states that lag behind first. The others wait
            // until those have caught up, which merges equal ones.
            j += 1;
            if next.len > 0 {
                let order = compare_states(state, w.pool[next[next.len - 1]]);
                if order == 0 { insert_state(w, next, state); continue; }
                if order > 0 {
                    next.append(current[j - 1..]);
                    current.pop_n(current.len - j + 1);
                    break;
                }
            }
            let graph = find_graph(graphs, frame_symbol(state.stack[top(state)]));
            if graph >= 0 { walk_children(b, lang, graphs, w, next, deeper, state, graph, depth_limit); }
        }
        let swap .= current;
        current .= next;
        next .= swap;
    }
    // Leave all states reusable, whichever array holds them now.
    empty(w, current);
    empty(w, next);
    empty(w, deeper);
}

// Follow each symbol that the parse table allows after this state and that
// belongs to a production of the parent.
fn walk_children(b: const QueryBuilder&, lang: const language::Language&, graphs: const Subgraphs&,
                 w: Walk&, next: u32[>..]&, deeper: u32[>..]&,
                 state: const WalkState&, graph: i64, depth_limit: i64) {
    let moves = moves_from(lang, graphs, w, graph, state.stack[top(state)]);
    for i in moves.start..moves.end {
        let move = w.moves[i];
        visit_child(b, lang, w, next, deeper, state, move, depth_limit);
    }
}

// Slots of an open-addressing table. Keys are never zero.
fn move_slot(known: const MoveSet[:], key: u64) -> i64 {
    let mask = known.len - 1;
    var at = (((key * 0x9e3779b97f4a7c15) >> 32) as i64) & mask;
    while known[at].key != 0 && known[at].key != key { at = (at + 1) & mask; }
    at
}

fn moves_from(lang: const language::Language&, graphs: const Subgraphs&, w: Walk&, graph: i64, parent: u64) -> Extent {
    if w.known.len == 0 || w.moves.len > MAX_MOVES {
        w.moves.clear();
        w.known.clear();
        w.known.resize(1024, MoveSet {});
        w.known_count = 0;
    } else if w.known_count * 2 > w.known.len {
        var old: MoveSet[>..] = [];
        old.append(w.known);
        w.known.clear();
        w.known.resize(old.len * 2, MoveSet {});
        for set in old { if set.key != 0 { w.known[move_slot(w.known, set.key)] = set; } }
    }
    let state = frame_state(parent);
    let child = frame_child(parent);
    let key = ((graph + 1) as u64) << 32 | (state as u64) << 16 | (child as u64);
    let slot = move_slot(w.known, key);
    if w.known[slot].key != key {
        let start = w.moves.len;
        list_moves(lang, graphs, w, graph, state, child);
        w.known[slot] = MoveSet { key: key, moves: Extent { start: start, end: w.moves.len } };
        w.known_count += 1;
    }
    w.known[slot].moves
}

fn list_moves(lang: const language::Language&, graphs: const Subgraphs&, w: Walk&,
              graph: i64, state: i64, child: i64) {
    let known = transitions_from(lang, w, state);
    for i in known.start..known.end {
        let step = w.transitions[i];
        if !passes(graphs, graph, step.target) { continue; }
        let symbol: i64 = step.symbol;
        for &node in nodes_from(graphs, graph, step.target, if step.extra { child } else { child + 1 }) {
            let production = node_production(node);
            let alias = language::alias_at(lang, production, child);
            let visible = if alias != 0 { alias }
                else if (language::symbol_metadata(lang, symbol) & language::VISIBLE) != 0 { language::public_symbol(lang, symbol) }
                else { 0 };
            w.moves.push(Move {
                node: node, symbol: step.symbol, target: step.target, visible: visible as! u16,
                field: child_field(lang, production, child) as! u16,
            });
        }
    }
}

fn transitions_from(lang: const language::Language&, w: Walk&, state: i64) -> Extent {
    if w.transitions_of.len == 0 { w.transitions_of.resize(lang.state_count, Extent { start: -1, end: 0 }); }
    if w.transitions_of[state].start < 0 {
        let start = w.transitions.len;
        list_transitions(lang, w.transitions, state);
        w.transitions_of[state] = Extent { start: start, end: w.transitions.len };
    }
    w.transitions_of[state]
}

fn list_transitions(lang: const language::Language&, out: Transition[>..]&, state: i64) {
    var it = language::lookaheads(lang, state);
    while language::next(lang, it) {
        var target = it.next_state;
        var extra = false;
        if it.action_count > 0 {
            let action = lang.parse_actions[it.first_action + it.action_count - 1];
            if language::action_type(action) != language::SHIFT { continue; }
            extra = language::shift_extra(action);
            target = if extra { state } else { language::shift_state(action) };
        } else if target == 0 { continue; }
        out.push(Transition { symbol: it.symbol as! u16, target: target as! u16, extra: extra });
    }
}

fn child_field(lang: const language::Language&, production: i64, child: i64) -> i64 {
    for entry in language::field_map(lang, production) {
        if !language::entry_inherited(entry) && language::entry_child(entry) == child {
            return language::entry_field(entry);
        }
    }
    0
}

// Take one child of a production as the next node of the walk.
fn visit_child(b: const QueryBuilder&, lang: const language::Language&, w: Walk&,
               next: u32[>..]&, deeper: u32[>..]&, state: const WalkState&,
               move: Move, depth_limit: i64) {
    let step .= b.steps[state.step];
    let parent = state.stack[top(state)];
    let node = move.node;
    let symbol: i64 = move.symbol;
    let target: i64 = move.target;
    let visible: i64 = move.visible;
    var field = frame_field(parent);
    if field == 0 { field = move.field; }

    var after = state;
    var at = top(after);
    after.stack[at] = frame(node_child(node), frame_symbol(parent), target, frame_field(parent)) |
        (if node_done(node) { 1 } else { parent & 1 });
    let matched = child_matches(lang, state, step, visible, field);
    // A hidden child contributes its own children. It replaces a finished
    // parent, which needs no return.
    if !matched && visible == 0 && step.symbol != language::ERROR && symbol >= lang.token_count {
        if after.stack[at] & 1 == 0 {
            if after.depth + 1 >= MAX_DEPTH { w.aborted = true; return; }
            after.depth += 1;
            at = top(after);
        }
        after.stack[at] = frame(0, symbol, frame_state(parent), field);
        if recursion_depth(after) > depth_limit { insert_state(w, deeper, after); return; }
    }
    while after.depth > 0 && after.stack[at] & 1 != 0 {
        after.depth -= 1;
        at = top(after);
    }
    if matched {
        loop {
            after.step += 1;
            let depth = b.steps[after.step].depth;
            if depth == PATTERN_DONE || depth <= step.depth { break; }
        }
    } else if target == frame_state(parent) { return; }
    record_progress(b, w, next, after, step.depth, matched);
}

fn child_matches(lang: const language::Language&, state: const WalkState&, step: const QueryStep&,
                 visible: i64, field: i64) -> bool {
    // An error can take any place.
    if step.symbol == language::ERROR { return true; }
    if visible == 0 { return false; }
    if step.symbol == WILDCARD {
        if has(step, STEP_NAMED) &&
           (language::symbol_metadata(lang, visible) & language::NAMED) == 0 { return false; }
    } else if step.symbol != visible { return false; }
    if step.field != 0 && step.field != field { return false; }
    step.supertype == 0 || has_supertype(state, step.supertype)
}

// Note where the walk stops, at this step or at one of its alternatives.
// Repetitions do not matter to whether a step can fail.
fn record_progress(b: const QueryBuilder&, w: Walk&, next: u32[>..]&, after: WalkState&,
                   depth: i64, matched: bool) {
    loop {
        let step .= b.steps[after.step];
        if has(step, STEP_PASS_THROUGH) { after.step += 1; continue; }
        if !has(step, STEP_DEAD_END) {
            if step.depth != depth { insert_sorted(w.finished_parents, after.root); }
            else if after.depth == 0 { insert_sorted(w.final_steps, after.step); }
            else { insert_state(w, next, after); }
        }
        if !matched || step.alternative == NONE || step.alternative <= after.step { return; }
        after.step = step.alternative;
    }
}

// Mark the steps with captures and collect those with children. Return the
// first child that is no subtype of the supertype around it, or -1.
fn mark_steps(b: QueryBuilder&, lang: const language::Language&, parents: u32[>..]&) -> i64 {
    for i in b.steps.len {
        let step .= b.steps[i];
        if step.depth == PATTERN_DONE {
            set(step, STEP_PARENT_GUARANTEED | STEP_ROOT_GUARANTEED);
            continue;
        }
        let wildcard = step.symbol == WILDCARD;
        if step.captures[0] != NONE { set(step, STEP_CAPTURES); }
        var end = i + 1;
        while end < b.steps.len && b.steps[end].depth != PATTERN_DONE && b.steps[end].depth > step.depth {
            if b.steps[end].captures[0] != NONE { set(step, STEP_CAPTURES); }
            if !wildcard { set(b.steps[end], STEP_PARENT_GUARANTEED | STEP_ROOT_GUARANTEED); }
            end += 1;
        }
        if end == i + 1 { continue; }
        if !wildcard { parents.push(i as u32); continue; }
        if step.supertype == 0 || lang.abi_version < 15 { continue; }
        let kinds = language::subtypes(lang, step.supertype);
        for j in i + 1..end {
            let child = b.steps[j];
            if child.depth == step.depth + 1 && child.symbol != WILDCARD && !contains(kinds, child.symbol) { return j; }
        }
    }
    -1
}

fn offset_of(b: const QueryBuilder&, step: i64) -> i64 {
    for at in b.step_offsets { if at.step >= step { return at.byte; } }
    b.step_offsets[b.step_offsets.len - 1].byte
}

// Walk the children of one parent step. Return the offset of the step that
// makes the pattern impossible, or -1.
fn analyze_parent(b: QueryBuilder&, lang: const language::Language&, graphs: const Subgraphs&, w: Walk&,
                  parent: i64) -> i64 {
    let symbol = b.steps[parent].symbol;
    let depth = b.steps[parent].depth;
    if symbol == language::ERROR { return -1; }
    // A terminal has no children.
    let graph = find_graph(graphs, symbol);
    if graph < 0 { return offset_of(b, parent + 1); }
    for state in starts_of(graphs, graph) {
        var first = WalkState { depth: 1, step: parent + 1, root: symbol, .. };
        first.stack[0] = frame(0, symbol, state, 0);
        add_state(w, w.current, first);
    }
    w.aborted = false;
    walk_patterns(b, lang, graphs, w);
    if w.aborted {
        // Every step might fail.
        for j in parent + 1..b.steps.len {
            let step .= b.steps[j];
            if step.depth <= depth || step.depth == PATTERN_DONE { break; }
            if !has(step, STEP_DEAD_END) { unset(step, STEP_PARENT_GUARANTEED | STEP_ROOT_GUARANTEED); }
        }
        return -1;
    }
    if w.finished_parents.len == 0 {
        return offset_of(b, if w.final_steps.len > 0 { w.final_steps[w.final_steps.len - 1] } else { parent });
    }
    for id in w.final_steps {
        let step .= b.steps[id];
        if step.depth != PATTERN_DONE && step.depth > depth && !has(step, STEP_DEAD_END) {
            unset(step, STEP_PARENT_GUARANTEED | STEP_ROOT_GUARANTEED);
        }
    }
    -1
}

// A predicate can reject its captures, so nothing up to them is certain.
fn distrust_predicates(b: QueryBuilder&) {
    for pattern in b.patterns {
        let first: i64 = pattern.predicates.offset;
        let operands = b.predicates[first..first + pattern.predicates.len];
        let start: i64 = pattern.steps.offset;
        for &step in b.steps[start..start + pattern.steps.len] {
            for id in step.captures {
                if id == NONE { break; }
                if captured_by(operands, id) { unset(step, STEP_ROOT_GUARANTEED); break; }
            }
        }
    }
}

fn captured_by(operands: const PredicateStep[:], id: u16) -> bool {
    for step in operands { if step.kind == PREDICATE_CAPTURE && step.value == id { return true; } }
    false
}

// A pattern that can fail at a step can fail at each step before it.
fn propagate_failures(b: QueryBuilder&) {
    var done = false;
    while !done {
        done = true;
        var i = b.steps.len - 1;
        while i > 0 {
            if b.steps[i].depth != PATTERN_DONE && !certain(b, i) {
                let before .= b.steps[i - 1];
                if !has(before, STEP_DEAD_END) && before.depth != PATTERN_DONE && has(before, STEP_ROOT_GUARANTEED) {
                    unset(before, STEP_ROOT_GUARANTEED);
                    done = false;
                }
            }
            i -= 1;
        }
    }
}

fn certain(b: const QueryBuilder&, step: i64) -> bool {
    var at = step;
    while !has(b.steps[at], STEP_ROOT_GUARANTEED) {
        let next = b.steps[at].alternative;
        if next == NONE || next < step { return false; }
        at = next;
    }
    true
}

// Find the hidden repetitions in which a pattern of several siblings can
// match, since the cursor may skip the others.
fn find_rootless(b: QueryBuilder&, lang: const language::Language&, graphs: const Subgraphs&, w: Walk&) {
    for i in b.pattern_map.len {
        let entry = b.pattern_map[i];
        if entry.rooted || b.steps[entry.step].symbol == WILDCARD { continue; }
        for symbol, graph in graphs.symbols {
            if (language::symbol_metadata(lang, symbol) & (language::VISIBLE | language::NAMED)) != 0 { continue; }
            for state in starts_of(graphs, graph) {
                var first = WalkState { depth: 1, step: entry.step, root: symbol, .. };
                first.stack[0] = frame(0, symbol, state, 0);
                add_state(w, w.current, first);
            }
        }
        walk_patterns(b, lang, graphs, w);
        if w.finished_parents.len > 0 { b.patterns[entry.pattern].non_local = true; }
        for symbol in w.finished_parents { insert_sorted(b.rootless_repeats, symbol); }
    }
}

// Return the offset of an impossible pattern, or -1.
fn analyze_patterns(b: QueryBuilder&, lang: const language::Language&) -> i64 {
    var parents: u32[>..] = [];
    let mismatch = mark_steps(b, lang, parents);
    if mismatch >= 0 { return offset_of(b, mismatch); }
    var graphs = Subgraphs {};
    build_graphs(graphs, b, lang, parents);
    var w = Walk {};
    for parent in parents {
        let offset = analyze_parent(b, lang, graphs, w, parent);
        if offset >= 0 { return offset; }
    }
    distrust_predicates(b);
    if b.steps.len > 0 { propagate_failures(b); }
    find_rootless(b, lang, graphs, w);
    -1
}

// ts_query_new. The builder keeps the result until the next call. Return
// an error kind and its byte offset.
fn compile(b: QueryBuilder&, lang: const language::Language&, source: const u8[:]) -> i64, i64 {
    clear(b);
    b.negated_fields.push(0);
    if lang.abi_version < 13 || lang.abi_version > 15 { return QUERY_LANGUAGE, 0; }
    let error, at = parse_patterns(b, lang, source);
    if error != 0 { return error, at; }
    let offset = analyze_patterns(b, lang);
    if offset >= 0 { return QUERY_STRUCTURE, offset; }
    return 0, 0;
}
