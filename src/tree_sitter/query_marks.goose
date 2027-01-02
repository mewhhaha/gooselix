// A search of a whole document can spend most of its time where no pattern
// can start. Flags in the tree tell in which subtrees one does. An edited tree
// keeps most of its subtrees with their flags, so later searches only look at
// the new ones.
namespace query;

import std;
import tree_sitter.language;
import tree_sitter.query;
import tree_sitter.subtree;

// What the chosen patterns of one query start with.
root struct Roots {
    known: bool = false,
    everywhere: bool = false,       // some pattern can start at any node
    errors: bool = false,
    symbols: bool[>..] = [],        // by symbol of the grammar
    productions: bool[>..] = [],    // whether one gives a child such an alias
}

fn find_roots(r: Roots&, q: const Query&, lang: const language::Language&, only: const bool[:]) {
    r.known = true;
    r.errors = starts_pattern(q, only, language::ERROR);
    for entry in q.pattern_map[..q.wildcard_roots] { r.everywhere = r.everywhere || only[entry.pattern]; }
    for symbol in language::total_symbol_count(lang) {
        r.symbols.push(starts_pattern(q, only, language::public_symbol(lang, symbol)));
    }
    for production in max(lang.production_id_count, 1) {
        r.productions.push(false);
        for alias in language::alias_sequence(lang, production) {
            if alias != 0 && starts_pattern(q, only, alias) { r.productions[production] = true; }
        }
    }
}

fn starts_pattern(q: const Query&, only: const bool[:], symbol: i64) -> bool {
    let first, found = search_patterns(q, symbol);
    if !found { return false; }
    for entry in q.pattern_map[first..] {
        if q.steps[entry.step].symbol != symbol { break; }
        if only[entry.pattern] { return true; }
    }
    false
}

struct Unsearched { node: u32, above: u32 }

// Return the flag of the subtrees in which a pattern starts, or zero if that
// can be anywhere.
fn mark_fertile(f: sitter::Forest&, lang: const language::Language&, r: const Roots&, root: u64) -> i64 {
    if r.everywhere || sitter::is_inline(root) { return 0; }
    if sitter::has(f, root, sitter::SEARCHED) { return sitter::FERTILE; }
    var queue: Unsearched[>..] = [Unsearched { node: (root >> 1) as! u32, above: 0 }];
    var at = 0;
    while at < queue.len {
        let id: i64 = queue[at].node;
        let node = f.nodes[id];
        // See alias_at about more children than any production has.
        var fertile = r.productions[node.production_id] ||
            (node.production_id != 0 && node.child_count > lang.max_alias_sequence_length);
        for child in sitter::subtree_children(f, sitter::heap(id)) {
            let symbol = sitter::subtree_symbol(f, child);
            fertile = fertile || (if symbol < r.symbols.len { r.symbols[symbol] } else { r.errors });
            if sitter::subtree_child_count(f, child) == 0 { continue; }
            let flags = sitter::subtree_flags(f, child);
            if flags & sitter::SEARCHED == 0 { queue.push(Unsearched { node: (child >> 1) as! u32, above: at as! u32 }); }
            else { fertile = fertile || flags & sitter::FERTILE != 0; }
        }
        f.nodes[id].flags |= sitter::SEARCHED;
        var above = at;
        while fertile && !sitter::has(f, sitter::heap(queue[above].node), sitter::FERTILE) {
            f.nodes[queue[above].node].flags |= sitter::FERTILE;
            above = queue[above].above;
        }
        at += 1;
    }
    sitter::FERTILE
}
