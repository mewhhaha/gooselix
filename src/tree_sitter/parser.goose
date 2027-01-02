// Port of Tree-sitter's parser.c, see LICENSE-tree-sitter. It is an
// incremental GLR parser: ambiguous input forks the stack into versions
// that are merged or pruned as parsing goes on, and an error makes it
// search for the cheapest way to skip or insert tokens.
//
// Unlike the C one, a parse that is cancelled cannot be resumed. All
// of the parser's state lives in `parse`.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.lexer;
import tree_sitter.subtree;
import tree_sitter.stack;
import tree_sitter.reuse;
import tree_sitter.vm;
import tree_sitter.external;
import tree_sitter.scanners.ports;
import tree_sitter.ranges;
import tree_sitter.tree;
import tree_sitter.parse_state;
import tree_sitter.tokens;
import tree_sitter.actions;
import tree_sitter.recovery;
import tree_sitter.repetition;

// Process one token with a version. Returns false if the parse has to stop.
fn advance_version(p: Parser&, version: i64, allow_reuse: bool) -> bool {
    var state = stack_state(p.s, version);
    let position = stack_position(p.s, version).bytes;
    let last_token = p.s.heads[version].last_external_token;
    var entry = 0;
    var lookahead: u64 = 0;
    if allow_reuse { lookahead = reuse_node(p, version, state, position, last_token, entry); }
    let reused = lookahead != 0;
    if !reused { lookahead = cached_token(p, state, position, last_token, entry); }

    var needs_lex = lookahead == 0;
    loop {
        if needs_lex {
            needs_lex = false;
            lookahead = lex_token(p, version, state);
            if p.cancelled { return false; }
            if lookahead != 0 { set_cached_token(p, position, last_token, lookahead); }
            // Without a token, a nonterminal extra ends here. Its
            // reduction is stored under the end of the file.
            entry = language::table_entry(p.lang, state, subtree_symbol(p.f, lookahead));
        }
        if !check_progress(p, 1) {
            release(p.f, lookahead);
            return false;
        }

        let count = language::action_count(p.lang, entry);
        let repeats = language::repeats(p.lang, entry);
        if (count == 1 || repeats) && version_count(p.s) == 1 {
            let action = p.lang.parse_actions[entry+1];
            if language::action_type(action) == language::REDUCE &&
               reduce_in_place(p, reduction(action), repeats, lookahead == 0) {
                state = stack_state(p.s, 0);
                if lookahead == 0 { needs_lex = true; }
                else { entry = language::table_entry(p.lang, state, subtree_leaf_symbol(p.f, lookahead)); }
                continue;
            }
        }

        // A reduction creates a new version. A shift updates this one and
        // ends the turn.
        var reduced = false;
        var last_reduction = NO_VERSION;
        for i in entry+1..entry+1+count {
            let action = p.lang.parse_actions[i];
            let kind = language::action_type(action);
            if kind == language::REDUCE {
                let created = reduce(p, version, reduction(action), count > 1, repeats, lookahead == 0);
                reduced = true;
                if created != NO_VERSION { last_reduction = created; }
                continue;
            }
            if kind == language::SHIFT {
                if language::shift_repetition(action) { continue; }
                shift_action(p, version, state, lookahead, action);
            } else if kind == language::ACCEPT {
                accept(p, version, lookahead);
                return true;
            } else {
                if subtree_child_count(p.f, lookahead) > 0 {
                    lookahead = breakdown_lookahead(p, lookahead) { !begins_in(p.f, it, ERROR_STATE) };
                }
                recover(p, version, lookahead);
            }
            if reused { reusable_advance(p.reuse, p.f); }
            return true;
        }

        // Go on with the result of the last reduction.
        if last_reduction != NO_VERSION {
            renumber_version(p.s, p.f, last_reduction, version);
            state = stack_state(p.s, version);
            if lookahead == 0 { needs_lex = true; }
            else { entry = language::table_entry(p.lang, state, subtree_leaf_symbol(p.f, lookahead)); }
            continue;
        }
        // Or the reduction was merged into another version.
        if reduced {
            release(p.f, lookahead);
            halt(p.s, version);
            return true;
        }

        // C does not reuse fragile nodes at all. Take this one apart before
        // its first token is tried as a word.
        if reused && subtree_child_count(p.f, lookahead) > 0 {
            lookahead = breakdown_lookahead(p, lookahead) { is_fragile(p.f, it) };
        }
        if becomes_word(p, state, lookahead, entry) {
            lookahead = set_symbol(p.f, p.lang, make_mut(p.f, lookahead), p.lang.keyword_capture_token);
            continue;
        }

        // The subtree before the lookahead may have been reused wrongly.
        if breakdown_top_of_stack(p, version) {
            state = stack_state(p.s, version);
            release(p.f, lookahead);
            needs_lex = true;
            continue;
        }

        // This is an error, but it only matters if no other version can
        // go on.
        pause(p.s, version, lookahead);
        return true;
    }
}

fn shift_action(p: Parser&, version: i64, state: i64, given: u64, action: u64) {
    let extra = language::shift_extra(action);
    var lookahead = given;
    var next = if extra { state } else { language::shift_state(action) };
    if subtree_child_count(p.f, lookahead) > 0 {
        // Versions can meet after each item, and the first to do so matters.
        let alone = version_count(p.s) == 1;
        lookahead = breakdown_lookahead(p, lookahead) { !begins_in(p.f, it, state) || (!alone && is_fragile(p.f, it)) };
        next = language::next_state(p.lang, state, subtree_symbol(p.f, lookahead));
    }
    shift(p, version, next, lookahead, extra);
}

// A keyword that is not valid here can still be an ordinary word.
fn becomes_word(p: Parser&, state: i64, lookahead: u64, entry: i64&) -> bool {
    let word = p.lang.keyword_capture_token;
    let symbol = subtree_symbol(p.f, lookahead);
    if !has(p.f, lookahead, KEYWORD) || symbol == word || language::is_reserved_word(p.lang, state, symbol) {
        return false;
    }
    entry = language::table_entry(p.lang, state, word);
    language::action_count(p.lang, entry) > 0
}

// Order the versions from the most to the least promising, merge equal ones
// and drop those that are clearly worse. Returns the least cost of an error.
fn condense_stack(p: Parser&) -> u32 {
    var min_cost = MAX_BYTE;
    var i = 0;
    while i < version_count(p.s) {
        if is_halted(p.s, i) {
            remove_version(p.s, p.f, i);
            continue;
        }
        let status = version_status(p.s, i);
        if !status.in_error { min_cost = min(min_cost, status.cost); }
        var j = 0;
        while j < i {
            let order = compare_versions(version_status(p.s, j), status);
            if order == TAKE_RIGHT {
                remove_version(p.s, p.f, j);
                i -= 1;
                continue;
            }
            if order == TAKE_LEFT {
                remove_version(p.s, p.f, i);
                i -= 1;
                break;
            }
            if merge_versions(p.s, p.f, j, i) {
                i -= 1;
                break;
            }
            if order == PREFER_RIGHT { swap_versions(p.s, i, j); }
            j += 1;
        }
        i += 1;
    }
    while version_count(p.s) > MAX_VERSIONS { remove_version(p.s, p.f, MAX_VERSIONS); }
    resume_best_version(p, min_cost)
}

// If the best version is paused, start its error recovery. Other paused
// versions are removed.
fn resume_best_version(p: Parser&, given_cost: u32) -> u32 {
    var min_cost = given_cost;
    var found = false;
    var i = 0;
    var count = version_count(p.s);
    while i < count {
        if !is_paused(p.s, i) { found = true; }
        else if !found && p.accept_count < MAX_VERSIONS {
            min_cost = stack_error_cost(p.s, i);
            handle_error(p, i, resume(p.s, i));
            found = true;
        } else {
            remove_version(p.s, p.f, i);
            count -= 1;
            continue;
        }
        i += 1;
    }
    min_cost
}

// Advance all versions in turn until one has reached the end. Returns false
// if it stops after this position because there is only one version, without
// an error. It can go on from there.
fn run_versions(p: Parser&, pause_at: u32 = MAX_BYTE) -> bool {
    loop {
        if pause_at < p.last_position && version_count(p.s) == 1 && is_active(p.s, 0) &&
           stack_error_cost(p.s, 0) == 0 { return false; }
        var position: u32 = 0;
        var count = version_count(p.s);
        var version = 0;
        while version < count {
            while is_active(p.s, version) {
                if !advance_version(p, version, count == 1) { return true; }
                position = stack_position(p.s, version).bytes;
                if position > p.last_position || (version > 0 && position == p.last_position) {
                    p.last_position = position;
                    break;
                }
            }
            version += 1;
            count = version_count(p.s);
        }
        let min_cost = condense_stack(p);
        // Drop the other versions, which may share parts of the finished
        // tree. Balancing only changes subtrees without other owners.
        if p.finished != 0 && subtree_error_cost(p.f, p.finished) < min_cost {
            clear_stack(p.s, p.f);
            return true;
        }
        while p.difference < p.w.differences.len &&
              p.w.differences[p.difference].end_byte <= position { p.difference += 1; }
        if count == 0 { return true; }
    }
}

// What a single version has read so far, under a hidden root.
fn unfinished_tree(p: Parser&) -> u64 {
    var subtrees: u64[>..] = [];
    var n .= p.s.nodes[p.s.heads[0].node];
    while n.link_count > 0 {
        let t = n.links[0].subtree;
        if t != 0 {
            retain(p.f, t);
            subtrees.push(t);
        }
        n .= p.s.nodes[n.links[0].node];
    }
    reverse(subtrees[..]);
    new_node(p.f, p.lang, language::END, subtrees, 0)
}

// Repetitions come out of the parser as left-recursive chains. Make those
// that belong to this tree alone into balanced ones.
fn balance_tree(p: Parser&) -> bool {
    p.w.balance.clear();
    push_unshared_parent(p, p.finished);
    while p.w.balance.len > 0 {
        if !check_progress(p, 1) { return false; }
        let t = p.w.balance[p.w.balance.len-1];
        if !balance_chain(p, t) { return false; }
        p.w.balance.pop();
        for child in subtree_children(p.f, t) { push_unshared_parent(p, child); }
    }
    true
}

fn push_unshared_parent(p: Parser&, t: u64) {
    if subtree_child_count(p.f, t) > 0 && p.f.nodes[t >> 1].refs == 1 { p.w.balance.push(t); }
}

fn balance_chain(p: Parser&, t: u64) -> bool {
    if subtree_repeat_depth(p.f, t) == 0 { return true; }
    let children = subtree_children(p.f, t);
    var left = subtree_repeat_depth(p.f, children[0])-subtree_repeat_depth(p.f, children[children.len-1]);
    if left <= 0 { return true; }
    var i = left/2;
    while i > 0 {
        compress(p.f, p.lang, t, i, p.reuses, p.w.balance);
        left -= i;
        if !check_progress(p, max((i >> 4) & 255, 1)) { return false; }
        i /= 2;
    }
    true
}

// ---- entry point ---------------------------------------------------------

// Parse the source into the empty tree `out`. An old tree that has been
// edited to match the source lets the parser reuse its unchanged parts. No
// ranges means all of the source. Returns false if the deadline has passed,
// memory has run out, or an external scanner failed.
fn parse(f: Forest&, lang: const language::Language&, source: Source&, ranges: const Range[:],
         old: const Tree?, out: Tree&) -> bool {
    parse(f, lang, source, ranges, old, out, MAX_BYTE) {}
}

// The same, but calls F() once with a tree of what comes before some position
// after `pause_at` in OUT. Constructs that are still open there are missing.
fn parse<F>(f: Forest&, lang: const language::Language&, source: Source&, ranges: const Range[:],
            old: const Tree?, out: Tree&, pause_at: u32) -> bool {
    out.ranges.clear();
    if ranges.len > 0 { out.ranges.append(ranges); }
    else { out.ranges.push(Range { end_byte: MAX_BYTE, end: Point { row: MAX_BYTE, column: MAX_BYTE }, .. }); }

    var stack = Stack {};
    var scratch = Scratch {};
    var old_nodes = ReusableNode {};
    var scanner = scanner::Scanner {};
    if lang.scan_port == ports::MACHINE { scanner::create(lang, scanner); } else { external::create(lang.scan_port); }
    clear_stack(stack, f);
    var p = Parser {
        lang: lang, f: f, s: stack, w: scratch, reuse: old_nodes, scanner: scanner,
        lexer: Lexer { source: source, ranges: out.ranges, chunk: source.head[..0], .. }, ..
    };
    let start = Length {};
    lexer_goto(p.lexer, start);
    if old {
        range_differences(old.ranges, out.ranges, scratch.differences);
        reset_reusable(old_nodes, f, tree_root(f, old));
        p.reuses = true;
        // A token that spans a gap between ranges can depend on where its
        // parent began.
        p.reuses_whole = old.ranges.len == 1 && out.ranges.len == 1 && scratch.differences.len == 0;
    }
    if !run_versions(p, pause_at) {
        set_tree_root(f, out, unfinished_tree(p));
        F();
        release(f, tree_root(f, out));
        free_slots(f, out.root, 1);
        out.root = 0;
        let _ = run_versions(p);
    }
    let ok = !p.cancelled && p.finished != 0 && balance_tree(p) && !source_expired(source);

    set_cached_token(p, 0, 0, 0);
    for head in stack.heads { delete_head(stack, f, head); }
    if lang.scan_port == ports::MACHINE { scanner::destroy(lang, scanner); }
    if ok { set_tree_root(f, out, p.finished); } else { release(f, p.finished); }
    ok
}
