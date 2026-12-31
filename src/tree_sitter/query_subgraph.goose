// The "analysis subgraphs" of tree-sitter/lib/src/query.c. For each parent
// symbol of a query and each hidden symbol of the grammar, list the parse
// states where its node can start and those passed while building it.
namespace query;

import std;
import tree_sitter.language;
import tree_sitter.query_parse;
import tree_sitter.query_set;

const MAX_PREDECESSORS = 256;

// A node packs parse state, child index, a mark for a completed parent and
// production id from high to low bits, which sorts it like the original.
fn pack_node(state: i64, child: i64, done: bool, production: i64) -> u64 {
    (state as u64) << 24 | ((child & 127) as u64) << 17 | (if done { 65536 } else { 0 }) | (production as u64)
}
fn node_state(n: u64) -> i64 { (n >> 24) as i64 }
fn node_child(n: u64) -> i64 { ((n >> 17) & 127) as i64 }
fn node_done(n: u64) -> bool { n & 65536 != 0 }
fn node_production(n: u64) -> i64 { (n & 65535) as i64 }

root struct Subgraphs {
    symbols: u16[>..] = [],
    starts: Extent[>..] = [],
    nodes: Extent[>..] = [],
    start_states: u16[>..] = [],
    all_nodes: u64[>..] = [],
    // One bit per graph and parse state, set if any node has the state.
    passed: u64[>..] = [],
    row: i64 = 0,
}

fn passes(g: const Subgraphs&, graph: i64, state: i64) -> bool {
    (g.passed[graph * g.row + (state >> 6)] >> (state & 63)) & 1 != 0
}

fn find_graph(g: const Subgraphs&, symbol: i64) -> i64 {
    var lo = 0;
    var hi = g.symbols.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if g.symbols[mid] < symbol { lo = mid + 1; } else { hi = mid; }
    }
    if lo < g.symbols.len && g.symbols[lo] == symbol { lo } else { -1 }
}

fn starts_of(g: const Subgraphs&, graph: i64) -> const u16[:] {
    g.start_states[g.starts[graph].start..g.starts[graph].end]
}

// The nodes for one parse state and child index, whatever the production.
fn nodes_from(g: const Subgraphs&, graph: i64, state: i64, child: i64) -> const u64[:] {
    let nodes = g.all_nodes[g.nodes[graph].start..g.nodes[graph].end];
    let wanted = pack_node(state, child, false, 0);
    var lo = 0;
    var hi = nodes.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if nodes[mid] < wanted { lo = mid + 1; } else { hi = mid; }
    }
    var end = lo;
    while end < nodes.len && nodes[end] >> 17 == wanted >> 17 { end += 1; }
    nodes[lo..end]
}

// Values recorded for a state or a graph while scanning the parse table, as
// linked lists in insertion order. Link zero ends a list.
struct Link { value: u64 = 0, next: u32 = 0 }
struct List { first: u32 = 0, last: u32 = 0, len: u32 = 0 }

root struct Lists {
    heads: List[>..] = [],
    links: Link[>..] = [],
}

fn reset(l: Lists&, count: i64) {
    l.heads.resize(count, List {});
    l.links.push(Link {});
}

fn add(l: Lists&, list: i64, value: u64) {
    let id = l.links.len as u32;
    l.links.push(Link { value: value, .. });
    let head .= l.heads[list];
    if head.len == 0 { head.first = id; } else { l.links[head.last].next = id; }
    head.last = id;
    head.len += 1;
}

fn last(l: const Lists&, list: i64) -> u64 { l.links[l.heads[list].last].value }

fn each<F>(l: const Lists&, list: i64) {
    var at = l.heads[list].first;
    while at != 0 {
        F(l.links[at].value);
        at = l.links[at].next;
    }
}

// The original keeps a bounded table and only skips a repeat of the
// previous entry.
fn add_predecessor(l: Lists&, state: i64, predecessor: i64) {
    let count = l.heads[state].len;
    if count == 0 || (count < MAX_PREDECESSORS && last(l, state) != predecessor as u64) {
        add(l, state, predecessor as u64);
    }
}

fn collect_symbols(b: const QueryBuilder&, lang: const language::Language&, parents: const u32[:], wanted: i32[>..]&) {
    // The error symbol can be a parent as well.
    wanted.resize(65536, -1);
    for step in parents { wanted[b.steps[step].symbol] = 0; }
    for symbol in lang.token_count..lang.symbol_count {
        if (language::symbol_metadata(lang, symbol) & language::VISIBLE) == 0 { wanted[symbol] = 0; }
    }
}

// Scan the parse table once for the states where a symbol starts, those
// where it is reduced, and the predecessors of every state.
fn scan_table(lang: const language::Language&, slots: const i32[:], starts: Lists&, ends: Lists&, before: Lists&) {
    for state in 1..lang.state_count {
        let primary = language::state_is_primary(lang, state);
        var it = language::lookaheads(lang, state);
        while language::next(lang, it) {
            if it.action_count > 0 {
                for action in lang.parse_actions[it.first_action..it.first_action + it.action_count] {
                    let kind = language::action_type(action);
                    if kind == language::REDUCE { add_end(lang, slots, ends, state, action); }
                    else if kind == language::SHIFT && !language::shift_extra(action) {
                        add_predecessor(before, language::shift_state(action), state);
                    }
                }
            } else if it.next_state != 0 {
                if it.next_state != state { add_predecessor(before, it.next_state, state); }
                if !primary { continue; }
                for symbol in language::aliases_for_symbol(lang, it.symbol) {
                    let graph = slots[symbol];
                    if graph >= 0 && (starts.heads[graph].len == 0 || last(starts, graph) != state as u64) {
                        add(starts, graph, state as u64);
                    }
                }
            }
        }
    }
}

// One completed production per state and symbol is enough for the original.
fn add_end(lang: const language::Language&, slots: const i32[:], ends: Lists&, state: i64, action: u64) {
    for symbol in language::aliases_for_symbol(lang, language::reduce_symbol(action)) {
        let graph = slots[symbol];
        if graph < 0 || (ends.heads[graph].len > 0 && node_state(last(ends, graph)) == state) { continue; }
        add(ends, graph, pack_node(state, language::reduce_child_count(action), true,
                                   language::reduce_production_id(action)));
    }
}

// An open-addressing set of packed nodes, which are never zero.
fn first_visit(seen: u64[>..]&, count: i64&, node: u64) -> bool {
    if (count + 1) * 2 > seen.len {
        var old: u64[>..] = [];
        old.append(seen);
        let size = max(256, seen.len * 2);
        seen.clear();
        seen.resize(size, 0);
        for item in old { if item != 0 { seen[vacancy(seen, item)] = item; } }
    }
    let at = vacancy(seen, node);
    if seen[at] == node { return false; }
    seen[at] = node;
    count += 1;
    true
}

fn vacancy(seen: const u64[:], node: u64) -> i64 {
    let mask = seen.len - 1;
    var at = (((node * 0x9e3779b97f4a7c15) >> 32) as i64) & mask;
    while seen[at] != 0 && seen[at] != node { at = (at + 1) & mask; }
    at
}

// Walk backward from the completed productions to their first child.
fn trace_nodes(g: Subgraphs&, before: const Lists&, start: i64, seen: u64[>..]&) {
    let known = seen.len;
    seen.clear();
    seen.resize(known, 0);
    var count = 0;
    var at = start;
    while at < g.all_nodes.len {
        let node = g.all_nodes[at];
        at += 1;
        let child = node_child(node);
        if child <= 1 { continue; }
        each(before, node_state(node)) { state =>
            let earlier = pack_node(state as i64, child - 1, false, node_production(node));
            if first_visit(seen, count, earlier) { g.all_nodes.push(earlier); }
        };
    }
    sort(g.all_nodes[start..]) { a, b => a < b };
}

fn build_graphs(g: Subgraphs&, b: const QueryBuilder&, lang: const language::Language&, parents: const u32[:]) {
    var slots: i32[>..] = [];
    collect_symbols(b, lang, parents, slots);
    var graphs = 0;
    for &slot in slots { if slot == 0 { slot = graphs as i32; graphs += 1; } }
    var starts = Lists {};
    var ends = Lists {};
    var before = Lists {};
    reset(starts, graphs);
    reset(ends, graphs);
    reset(before, lang.state_count);
    scan_table(lang, slots, starts, ends, before);

    g.row = (lang.state_count + 63) / 64;
    var seen: u64[>..] = [];
    for graph, symbol in slots {
        // No state completes the symbol, so no node can have it.
        if graph < 0 || ends.heads[graph].len == 0 { continue; }
        let first = g.start_states.len;
        each(starts, graph) { state => g.start_states.push(state as u16); };
        let start = g.all_nodes.len;
        each(ends, graph) { node => g.all_nodes.push(node); };
        trace_nodes(g, before, start, seen);
        g.symbols.push(symbol as u16);
        g.starts.push(Extent { start: first, end: g.start_states.len });
        g.nodes.push(Extent { start: start, end: g.all_nodes.len });
        let row = g.passed.len;
        g.passed.resize(row + g.row, 0);
        for node in g.all_nodes[start..] { g.passed[row + (node_state(node) >> 6)] |= 1 << (node_state(node) & 63); }
    }
}
