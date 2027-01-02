// A tree of words with the links of Aho and Corasick, for words in many
// languages at once. A failure link finds the longest proper suffix that
// also starts a word. Output links skip suffixes that are not words.
namespace hxre;

import std;

struct Prefix {
    parent: i64 = 0,
    symbol: i64 = -1,
    depth: i64 = 0,
    failure: i64 = 0,
    output: i64 = 0,
    // Set by the owner of the tree to mark a word.
    terminal: i64 = -1,
}

root struct Trie {
    prefixes: Prefix[>..] = [],
    edges: i64[>..] = [],
}

fn edge_slot(t: const Trie&, state: i64, symbol: i64) -> i64 {
    let mask = t.edges.len-1;
    var slot = (hash((state << 21) | symbol) & (mask as u64)) as i64;
    while t.edges[slot] != 0 {
        let next = t.prefixes[t.edges[slot]];
        if next.parent == state && next.symbol == symbol { break; }
        slot = (slot+1)&mask;
    }
    slot
}

fn prefix_step(t: const Trie&, state: i64, symbol: i64) -> i64 {
    var at = state;
    loop {
        let next = t.edges[edge_slot(t, at, symbol)];
        if next != 0 || at == 0 { return next; }
        at = t.prefixes[at].failure;
    }
}

// Words have TOTAL symbols at most.
fn begin_prefixes(t: Trie&, total: i64) {
    t.prefixes.clear();
    t.prefixes.push(Prefix {});
    t.edges.clear();
    var slots = 8;
    while slots <= 2*total { slots *= 2; }
    t.edges.resize(slots, 0);
}

fn extend_prefix(t: Trie&, state: i64, symbol: i64) -> i64 {
    let slot = edge_slot(t, state, symbol);
    if t.edges[slot] == 0 {
        t.edges[slot] = t.prefixes.len;
        t.prefixes.push(Prefix { parent: state, symbol: symbol, depth: t.prefixes[state].depth+1, .. });
    }
    t.edges[slot]
}

// Add the links in breadth-first order. A state can depend on a shorter
// prefix that was inserted later.
fn prefix_links(t: Trie&) {
    var children: i64[>..] = [];
    var siblings: i64[>..] = [0];
    children.resize(t.prefixes.len, 0);
    for id in 1..t.prefixes.len {
        let parent = t.prefixes[id].parent;
        siblings.push(children[parent]);
        children[parent] = id;
    }
    var order: i64[>..] = [0];
    var position = 0;
    while position < order.len {
        let parent = order[position];
        position += 1;
        var id = children[parent];
        while id != 0 {
            let state .= t.prefixes[id];
            if parent != 0 { state.failure = prefix_step(t, t.prefixes[parent].failure, state.symbol); }
            state.output = if state.terminal >= 0 { id } else { t.prefixes[state.failure].output };
            order.push(id);
            id = siblings[id];
        }
    }
}
