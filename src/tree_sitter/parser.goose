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
import tree_sitter.lex;
import tree_sitter.subtree;
import tree_sitter.stack;
import tree_sitter.reuse;
import tree_sitter.changed_ranges;
import tree_sitter.tree;

const MAX_VERSIONS = 6;
const MAX_VERSION_OVERFLOW = 4;
const MAX_SUMMARY_DEPTH = 16;
const MAX_COST_DIFFERENCE: u32 = 1800;
const OPERATIONS_PER_CHECK = 100;

struct ReduceAction { symbol: i64, count: i64, dynamic_precedence: i32, production_id: i64 }

root struct Scratch {
    actions: ReduceAction[>..<] = [],
    trees: u64[>..<] = [],
    balance: u64[>..<] = [],
    differences: Range[>..] = [],
}

// The last token read, in case another version needs the same.
struct TokenCache { token: u64 = 0, last_external_token: u64 = 0, byte: u32 = 0 }

struct Parser {
    lang: const language::Language&,
    f: Forest&,
    s: Stack&,
    w: Scratch&,
    reuse: ReusableNode&,
    lexer: Lexer,
    cache: TokenCache = TokenCache {},
    finished: u64 = 0,
    accept_count: i64 = 0,
    operations: i64 = 0,
    difference: i64 = 0,        // first of w.differences that still matters
    cancelled: bool = false,
}

struct VersionStatus { cost: u32, node_count: u32, dynamic_precedence: i32, in_error: bool }

const TAKE_LEFT = 0;
const PREFER_LEFT = 1;
const NO_PREFERENCE = 2;
const PREFER_RIGHT = 3;
const TAKE_RIGHT = 4;

// ---- progress ------------------------------------------------------------

// Counts operations, and tests now and then whether to give up.
fn check_progress(p: Parser&, operations: i64) -> bool {
    p.operations += operations;
    if p.operations >= OPERATIONS_PER_CHECK {
        p.operations = 0;
        if source_expired(p.lexer.source) || forest_full(p.f) { p.cancelled = true; }
    }
    !p.cancelled
}

// ---- comparing versions --------------------------------------------------

fn compare_versions(a: VersionStatus, b: VersionStatus) -> i64 {
    if a.in_error != b.in_error {
        if b.in_error { return if a.cost < b.cost { TAKE_LEFT } else { PREFER_LEFT }; }
        return if b.cost < a.cost { TAKE_RIGHT } else { PREFER_RIGHT };
    }
    if a.cost < b.cost {
        return if (b.cost-a.cost)*(1+a.node_count) > MAX_COST_DIFFERENCE { TAKE_LEFT } else { PREFER_LEFT };
    }
    if b.cost < a.cost {
        return if (a.cost-b.cost)*(1+b.node_count) > MAX_COST_DIFFERENCE { TAKE_RIGHT } else { PREFER_RIGHT };
    }
    if a.dynamic_precedence > b.dynamic_precedence { return PREFER_LEFT; }
    if b.dynamic_precedence > a.dynamic_precedence { return PREFER_RIGHT; }
    NO_PREFERENCE
}

fn version_status(s: Stack&, version: i64) -> VersionStatus {
    let paused = is_paused(s,version);
    VersionStatus {
        cost: stack_error_cost(s,version)+(if paused { COST_PER_SKIPPED_TREE } else { 0 }),
        node_count: node_count_since_error(s,version),
        dynamic_precedence: stack_dynamic_precedence(s,version),
        in_error: paused || stack_state(s,version) == ERROR_STATE,
    }
}

// Whether a version would be clearly worse than another at this cost.
fn better_version_exists(p: Parser&, version: i64, in_error: bool, cost: u32) -> bool {
    if p.finished != 0 && subtree_error_cost(p.f,p.finished) <= cost { return true; }
    let position = stack_position(p.s,version).bytes;
    let status = VersionStatus {
        cost: cost, node_count: node_count_since_error(p.s,version),
        dynamic_precedence: stack_dynamic_precedence(p.s,version), in_error: in_error,
    };
    for i in version_count(p.s) {
        if i == version || !is_active(p.s,i) || stack_position(p.s,i).bytes < position { continue; }
        let order = compare_versions(status,version_status(p.s,i));
        if order == TAKE_RIGHT { return true; }
        if order == PREFER_RIGHT && can_merge(p.s,p.f,i,version) { return true; }
    }
    false
}

// ---- tokens --------------------------------------------------------------

fn can_reuse_first_leaf(p: Parser&, state: i64, t: u64, entry: language::TableEntry) -> bool {
    let symbol = subtree_leaf_symbol(p.f,t);
    let mode = language::lex_mode_for_state(p.lang,state);
    // At the end of a nonterminal extra the parser reduces without a
    // token. It has to do the same when it parses again.
    if mode.lex_state == language::NO_LEX_STATE { return false; }

    let leaf_mode = language::lex_mode_for_state(p.lang,subtree_leaf_parse_state(p.f,t));
    // The token was read in a state that accepts the same tokens.
    if entry.count > 0 && mode == leaf_mode &&
       (symbol != p.lang.keyword_capture_token ||
        (!has(p.f,t,KEYWORD) && subtree_parse_state(p.f,t) == state)) { return true; }

    if subtree_size(p.f,t).bytes == 0 && symbol != language::END { return false; }
    // Nothing else that is valid here may conflict with it.
    mode.external_lex_state == 0 && entry.is_reusable
}

fn cached_token(p: Parser&, state: i64, position: u32, last_token: u64, entry: language::TableEntry&) -> u64 {
    let cache .= p.cache;
    if cache.token == 0 || cache.byte != position ||
       !scanner_state_eq(p.f,cache.last_external_token,last_token) { return 0; }
    entry = language::table_entry(p.lang,state,subtree_symbol(p.f,cache.token));
    if !can_reuse_first_leaf(p,state,cache.token,entry) { return 0; }
    retain(p.f,cache.token);
    cache.token
}

fn set_cached_token(p: Parser&, position: u32, last_token: u64, token: u64) {
    retain(p.f,token);
    retain(p.f,last_token);
    release(p.f,p.cache.token);
    release(p.f,p.cache.last_external_token);
    p.cache = TokenCache { token: token, last_external_token: last_token, byte: position };
}

// Find a subtree of the old tree at this position that the parser can take
// over, or return zero.
fn reuse_node(p: Parser&, version: i64, state: i64&, position: u32, last_token: u64,
              entry: language::TableEntry&) -> u64 {
    loop {
        let t = reusable_tree(p.reuse);
        if t == 0 { return 0; }
        let start = reusable_offset(p.reuse);
        // Included ranges that changed later on also affect the end.
        let end = if is_eof(p.f,t) { MAX_BYTE } else { start+subtree_total_bytes(p.f,t) };
        if start > position { return 0; }
        if start < position {
            if end <= position || !reusable_descend(p.reuse,p.f) { reusable_advance(p.reuse,p.f); }
            continue;
        }
        if !scanner_state_eq(p.f,p.reuse.last_external_token,last_token) {
            reusable_advance(p.reuse,p.f);
            continue;
        }
        if has(p.f,t,HAS_CHANGES|MISSING|FRAGILE_LEFT|FRAGILE_RIGHT) || is_error(p.f,t) ||
           ranges_intersect(p.w.differences,p.difference,start,end) {
            if !reusable_descend(p.reuse,p.f) {
                reusable_advance(p.reuse,p.f);
                breakdown_top_of_stack(p,version);
                state = stack_state(p.s,version);
            }
            continue;
        }
        entry = language::table_entry(p.lang,state,subtree_leaf_symbol(p.f,t));
        if !can_reuse_first_leaf(p,state,t,entry) {
            reusable_advance_past_leaf(p.reuse,p.f);
            return 0;
        }
        retain(p.f,t);
        return t;
    }
}

// Read a token with the lexers of a state. They run in the error state too
// if none of its own tokens matches, and then skip to where one does.
// Returns zero at the end of a nonterminal extra.
fn lex_token(p: Parser&, version: i64, state: i64) -> u64 {
    var mode = language::lex_mode_for_state(p.lang,state);
    if mode.lex_state == language::NO_LEX_STATE { return 0; }
    let start = stack_position(p.s,version);
    let last_token = p.s.heads[version].last_external_token;
    let l .= p.lexer;
    var error_mode = state == ERROR_STATE;
    var skipped = false;
    var error_start = Length {};
    var error_end = Length {};
    var lookahead_end: u32 = 0;
    lexer_reset(l,start);
    loop {
        let at = l.position;
        let column = l.column;
        if mode.external_lex_state != 0 {
            lexer_start(l);
            let found = scan_external(p,version,state,mode.external_lex_state,at,error_mode,lookahead_end);
            if p.cancelled { return 0; }
            if found { return external_token(p,start,lookahead_end,state,last_token); }
            lexer_reset(l,at);
            l.column = column;
        }
        lexer_start(l);
        let found = lex::lex(p.lang,l,mode.lex_state);
        lexer_finish(l,lookahead_end);
        if found { break; }
        if !error_mode {
            error_mode = true;
            mode = language::lex_mode_for_state(p.lang,ERROR_STATE);
            lexer_reset(l,start);
            continue;
        }
        if !skipped {
            skipped = true;
            error_start = l.token_start;
            error_end = l.token_start;
        }
        if l.position.bytes == error_end.bytes {
            if eof(l) { break; }
            advance(l,false);
        }
        error_end = l.position;
    }
    if skipped {
        return new_error(p.f,p.lang,length_sub(error_start,start),length_sub(error_end,error_start),
                         lookahead_end-error_end.bytes,state);
    }
    internal_token(p,start,lookahead_end,state)
}

fn scan_external(p: Parser&, version: i64, state: i64, external: i64, at: Length, error_mode: bool, lookahead_end: u32&) -> bool { false }
fn external_token(p: Parser&, start: Length, lookahead_end: u32, state: i64, last_token: u64) -> u64 { 0 }

fn internal_token(p: Parser&, start: Length, lookahead_end: u32, state: i64) -> u64 {
    let l .= p.lexer;
    let padding = length_sub(l.token_start,start);
    let size = length_sub(l.token_end,l.token_start);
    let end = l.token_end.bytes;
    var symbol = l.result_symbol;
    var flags = 0;
    // A word can be a keyword, which a lexer of its own recognizes.
    if symbol != 0 && symbol == p.lang.keyword_capture_token {
        lexer_reset(l,l.token_start);
        lexer_start(l);
        if lex::lex_keywords(p.lang,l) {
            flags = KEYWORD;
            if l.token_end.bytes == end && (language::has_actions(p.lang,state,l.result_symbol) ||
                                            language::is_reserved_word(p.lang,state,l.result_symbol)) {
                symbol = l.result_symbol;
            }
        }
    }
    new_leaf(p.f,p.lang,symbol,padding,size,lookahead_end-end,state,flags)
}

// ---- breaking down reused subtrees ---------------------------------------

// Replace a reused parent on top of the stack with its children, until the
// topmost is a leaf.
fn breakdown_top_of_stack(p: Parser&, version: i64) -> bool {
    var changed = false;
    loop {
        pop_pending(p.s,p.f,version);
        if p.s.slices.len == 0 { return changed; }
        changed = true;
        var pending = false;
        for slice in p.s.slices {
            var state = stack_state(p.s,slice.version);
            let parent = p.s.popped[slice.first];
            for i in subtree_child_count(p.f,parent) {
                let child = subtree_child(p.f,parent,i);
                pending = subtree_child_count(p.f,child) > 0;
                if is_error(p.f,child) { state = ERROR_STATE; }
                else if !has(p.f,child,EXTRA) {
                    state = language::next_state(p.lang,state,subtree_symbol(p.f,child));
                }
                retain(p.f,child);
                stack_push(p.s,p.f,slice.version,child,pending,state);
            }
            for i in slice.first+1..slice.past {
                stack_push(p.s,p.f,slice.version,p.s.popped[i],false,state);
            }
            release(p.f,parent);
        }
        if !pending { return changed; }
    }
}

// Descend into a reused lookahead that was not made for this state.
fn breakdown_lookahead(p: Parser&, lookahead: u64, state: i64) -> u64 {
    var t = reusable_tree(p.reuse);
    var descended = false;
    while subtree_child_count(p.f,t) > 0 && subtree_parse_state(p.f,t) != state {
        reusable_descend(p.reuse,p.f);
        t = reusable_tree(p.reuse);
        descended = true;
    }
    if !descended { return lookahead; }
    retain(p.f,t);
    release(p.f,lookahead);
    t
}

// ---- choosing between trees ----------------------------------------------

// Whether `right` should replace `left`.
fn select_tree(p: Parser&, left: u64, right: u64) -> bool {
    let left_cost = subtree_error_cost(p.f,left);
    let right_cost = subtree_error_cost(p.f,right);
    if left_cost != right_cost { return right_cost < left_cost; }
    let left_precedence = subtree_dynamic_precedence(p.f,left);
    let right_precedence = subtree_dynamic_precedence(p.f,right);
    if left_precedence != right_precedence { return right_precedence > left_precedence; }
    left_cost > 0 || compare_subtrees(p.f,left,right) > 0
}

// ---- parse actions -------------------------------------------------------

fn shift(p: Parser&, version: i64, state: i64, lookahead: u64, extra: bool) {
    let is_leaf = subtree_child_count(p.f,lookahead) == 0;
    var t = lookahead;
    if is_leaf && extra != has(p.f,t,EXTRA) { t = set_flag(p.f,make_mut(p.f,t),EXTRA,extra); }
    stack_push(p.s,p.f,version,t,!is_leaf,state);
    if has(p.f,t,EXTERNAL_TOKENS) {
        set_last_external_token(p.s,p.f,version,last_external_token(p.f,t));
    }
}

fn release_popped(p: Parser&, first: i64, past: i64) { for t in p.s.popped[first..past] { release(p.f,t); } }

// The end of a run of popped subtrees without its trailing extras. They go
// back on the stack after the parent and do not become its children.
fn without_extras(p: Parser&, slice: StackSlice) -> i64 {
    var past = slice.past;
    while past > slice.first && has(p.f,p.s.popped[past-1],EXTRA) { past -= 1; }
    past
}

// Pop the children of a production and push their parent. Earlier merges
// can leave several paths, and each makes a parent on a version of its own
// unless it leads to the same place. Returns the first new version.
fn reduce(p: Parser&, version: i64, action: ReduceAction, fragile: bool, ends_extra: bool) -> i64 {
    let initial_count = version_count(p.s);
    pop_count(p.s,p.f,version,action.count);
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
            remove_version(p.s,p.f,slice_version);
            release_popped(p,slice.first,slice.past);
            removed += 1;
            while i < slice_count && p.s.slices[i].version == slice.version {
                release_popped(p,p.s.slices[i].first,p.s.slices[i].past);
                i += 1;
            }
            continue;
        }

        var extras = without_extras(p,slice);
        var past = slice.past;
        var parent = new_node(p.f,p.lang,action.symbol,p.s.popped[slice.first..extras],action.production_id);
        // Choose between paths that lead to the same node.
        while i < slice_count && p.s.slices[i].version == slice.version {
            let other = p.s.slices[i];
            i += 1;
            let other_extras = without_extras(p,other);
            let candidate = new_node(p.f,p.lang,action.symbol,p.s.popped[other.first..other_extras],action.production_id);
            if select_tree(p,parent,candidate) {
                release_popped(p,extras,past);
                release(p.f,parent);
                parent = candidate;
                extras = other_extras;
                past = other.past;
            } else {
                release(p.f,candidate);
                release_popped(p,other_extras,other.past);
            }
        }

        let state = stack_state(p.s,slice_version);
        let next = language::next_state(p.lang,state,action.symbol);
        let n .= p.f.nodes[parent >> 1];
        if ends_extra && next == state { n.flags |= EXTRA; }
        if fragile || slice_count > 1 || initial_count > 1 {
            n.flags |= FRAGILE_LEFT|FRAGILE_RIGHT;
            n.parse_state = NO_STATE;
        } else { n.parse_state = state as! u16; }
        n.dynamic_precedence += action.dynamic_precedence;

        stack_push(p.s,p.f,slice_version,parent,false,next);
        for at in extras..past { stack_push(p.s,p.f,slice_version,p.s.popped[at],false,next); }
        for other in slice_version {
            if other != version && merge_versions(p.s,p.f,other,slice_version) {
                removed += 1;
                break;
            }
        }
    }
    if version_count(p.s) > initial_count { initial_count } else { NO_VERSION }
}

fn accept(p: Parser&, version: i64, lookahead: u64) {
    stack_push(p.s,p.f,version,lookahead,false,1);
    pop_all(p.s,p.f,version);
    for slice in p.s.slices {
        let root = root_from(p,slice_subtrees(p.s,slice));
        p.accept_count += 1;
        if p.finished == 0 { p.finished = root; }
        else if select_tree(p,p.finished,root) {
            release(p.f,p.finished);
            p.finished = root;
        } else { release(p.f,root); }
    }
    remove_version(p.s,p.f,p.s.slices[0].version);
    halt(p.s,version);
}

// The extras around the start symbol and the end token become children of
// the root.
fn root_from(p: Parser&, trees: const u64[:]) -> u64 {
    var at = trees.len-1;
    while has(p.f,trees[at],EXTRA) { at -= 1; }
    let start = trees[at];
    p.w.trees.clear();
    p.w.trees.append(trees[..at]);
    if subtree_child_count(p.f,start) > 0 {
        for child in subtree_children(p.f,start) {
            retain(p.f,child);
            p.w.trees.push(child);
        }
    }
    p.w.trees.append(trees[at+1..]);
    let root = new_node(p.f,p.lang,subtree_symbol(p.f,start),p.w.trees,subtree_production_id(p.f,start));
    release(p.f,start);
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
            if merge_versions(p.s,p.f,i,version) {
                merged = true;
                break;
            }
        }
        if merged {
            round += 1;
            continue;
        }

        let shifts = collect_reductions(p,stack_state(p.s,version),symbol);
        var reduced = NO_VERSION;
        for action in p.w.actions { reduced = reduce(p,version,action,true,false); }
        round += 1;
        if shifts { can_shift = true; }
        else if reduced != NO_VERSION && round <= MAX_VERSIONS {
            renumber_version(p.s,p.f,reduced,version);
            continue;
        } else if symbol != 0 { remove_version(p.s,p.f,version); }
        version = if version == first { count } else { version+1 };
    }
}

// Collect the distinct reductions in a state, for one symbol or for all.
// Returns whether something can be shifted as well.
fn collect_reductions(p: Parser&, state: i64, symbol: i64) -> bool {
    var shifts = false;
    p.w.actions.clear();
    let first = max(symbol,1);
    let past = if symbol != 0 { symbol+1 } else { p.lang.token_count };
    for candidate in first..past {
        let entry = language::table_entry(p.lang,state,candidate);
        for action in p.lang.parse_actions[entry.first..entry.first+entry.count] {
            let kind = language::action_type(action);
            if kind == language::SHIFT || kind == language::RECOVER {
                if !language::shift_extra(action) && !language::shift_repetition(action) { shifts = true; }
            } else if kind == language::REDUCE && language::reduce_child_count(action) > 0 {
                add_reduction(p.w.actions,reduction(action));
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

// ---- error recovery ------------------------------------------------------

// Pop down to a state from before the error and wrap what was popped in an
// ERROR node.
fn recover_to_state(p: Parser&, version: i64, depth: i64, goal: i64) -> bool {
    pop_count(p.s,p.f,version,depth);
    var previous = NO_VERSION;
    for i in p.s.slices.len {
        let slice = p.s.slices[i];
        if slice.version == previous {
            release_popped(p,slice.first,slice.past);
            continue;
        }
        if stack_state(p.s,slice.version) != goal {
            halt(p.s,slice.version);
            release_popped(p,slice.first,slice.past);
            continue;
        }

        p.w.trees.clear();
        let error = pop_error(p.s,p.f,slice.version);
        if error != 0 {
            for j in subtree_child_count(p.f,error) {
                let child = subtree_child(p.f,error,j);
                retain(p.f,child);
                p.w.trees.push(child);
            }
            release(p.f,error);
        }
        p.w.trees.append(slice_subtrees(p.s,slice));
        var past = p.w.trees.len;
        while past > 0 && has(p.f,p.w.trees[past-1],EXTRA) { past -= 1; }
        if past > 0 {
            let t = new_node(p.f,p.lang,language::ERROR,p.w.trees[..past],0);
            stack_push(p.s,p.f,slice.version,set_flag(p.f,t,EXTRA,true),false,goal);
        }
        for t in p.w.trees[past..] { stack_push(p.s,p.f,slice.version,t,false,goal); }
        previous = slice.version;
    }
    previous != NO_VERSION
}

// Look through the states from before the error for one in which the
// lookahead is valid.
fn recover_to_previous_state(p: Parser&, version: i64, lookahead: u64, count: i64) -> bool {
    let head = p.s.heads[version];
    let position = stack_position(p.s,version);
    let since_error = node_count_since_error(p.s,version);
    let cost = stack_error_cost(p.s,version);
    for i in head.summary..head.summary+head.summary_len {
        let entry = p.s.summaries[i];
        if entry.state == ERROR_STATE || entry.position.bytes == position.bytes { continue; }
        let depth = if since_error > 0 { entry.depth+1 } else { entry.depth };
        if version_exists_at(p.s,count,entry.state,position.bytes) { continue; }
        let new_cost = cost+(entry.depth as! u32)*COST_PER_SKIPPED_TREE+
            (position.bytes-entry.position.bytes)*COST_PER_SKIPPED_CHAR+
            (position.row-entry.position.row)*COST_PER_SKIPPED_LINE;
        if better_version_exists(p,version,false,new_cost) { return false; }
        if language::has_actions(p.lang,entry.state,subtree_symbol(p.f,lookahead)) &&
           recover_to_state(p,version,depth,entry.state) { return true; }
    }
    false
}

fn version_exists_at(s: const Stack&, count: i64, state: i64, byte: u32) -> bool {
    for i in count { if stack_state(s,i) == state && stack_position(s,i).bytes == byte { return true; } }
    false
}

// Go on from the error state. There are two ways, and both are tried:
// 1. Return to a state from before the error that accepts the lookahead.
// 2. Skip the lookahead, and stay in the error state.
fn recover(p: Parser&, version: i64, given: u64) {
    var lookahead = given;
    let previous_count = version_count(p.s);
    let since_error = node_count_since_error(p.s,version);
    let cost = stack_error_cost(p.s,version);
    let recovered = p.s.heads[version].summary_len > 0 && !is_error(p.f,lookahead) &&
        recover_to_previous_state(p,version,lookahead,previous_count);

    // Remove what failed attempts have left.
    var i = previous_count;
    while i < version_count(p.s) {
        if is_active(p.s,i) { i += 1; } else { remove_version(p.s,p.f,i); }
    }

    // At the end of the file wrap everything in an ERROR.
    if is_eof(p.f,lookahead) {
        stack_push(p.s,p.f,version,new_node(p.f,p.lang,language::ERROR,[],0),false,1);
        accept(p,version,lookahead);
        return;
    }

    let size = subtree_total_size(p.f,lookahead);
    let new_cost = cost+COST_PER_SKIPPED_TREE+size.bytes*COST_PER_SKIPPED_CHAR+size.row*COST_PER_SKIPPED_LINE;
    if (recovered && (version_count(p.s) > MAX_VERSIONS || has(p.f,lookahead,EXTERNAL_STATE_CHANGE))) ||
       better_version_exists(p,version,false,new_cost) {
        halt(p.s,version);
        release(p.f,lookahead);
        return;
    }
    if is_extra_token(p.lang,subtree_symbol(p.f,lookahead)) {
        lookahead = set_flag(p.f,make_mut(p.f,lookahead),EXTRA,true);
    }
    skip_token(p,version,lookahead,since_error > 0);
}

// Extra tokens do not count in the cost of an error.
fn is_extra_token(lang: const language::Language&, symbol: i64) -> bool {
    let entry = language::table_entry(lang,1,symbol);
    if entry.count == 0 { return false; }
    let action = lang.parse_actions[entry.first+entry.count-1];
    language::action_type(action) == language::SHIFT && language::shift_extra(action)
}

// Wrap the token in an ERROR, together with those skipped before it.
fn skip_token(p: Parser&, version: i64, lookahead: u64, extend: bool) {
    var error = new_node(p.f,p.lang,language::ERROR_REPEAT,[lookahead],0);
    if extend {
        pop_count(p.s,p.f,version,1);
        // If versions with different errors were merged, any one will do.
        let slice = p.s.slices[0];
        for other in p.s.slices[1..] { release_popped(p,other.first,other.past); }
        while version_count(p.s) > slice.version+1 { remove_version(p.s,p.f,slice.version+1); }
        renumber_version(p.s,p.f,slice.version,version);
        p.w.trees.clear();
        p.w.trees.append(slice_subtrees(p.s,slice));
        p.w.trees.push(error);
        error = new_node(p.f,p.lang,language::ERROR_REPEAT,p.w.trees,0);
    }
    stack_push(p.s,p.f,version,error,false,ERROR_STATE);
    if has(p.f,lookahead,EXTERNAL_TOKENS) {
        set_last_external_token(p.s,p.f,version,last_external_token(p.f,lookahead));
    }
}

// Enter the error state. A single missing token is inserted if that lets a
// version go on.
fn handle_error(p: Parser&, version: i64, given: u64) {
    var lookahead = given;
    let previous_count = version_count(p.s);
    all_potential_reductions(p,version,0);
    let count = version_count(p.s);
    let position = stack_position(p.s,version);

    var inserted = false;
    var v = version;
    while v < count {
        if !inserted { inserted = insert_missing_token(p,v,position,lookahead); }
        stack_push(p.s,p.f,v,0,false,ERROR_STATE);
        v = if v == version { previous_count } else { v+1 };
    }
    for _ in previous_count..count { merge_versions(p.s,p.f,version,previous_count); }
    record_summary(p.s,p.f,version,MAX_SUMMARY_DEPTH);

    // Deal with the current lookahead at once, so that the tree accounts
    // for how far the lexer has read to recognize it.
    if subtree_child_count(p.f,lookahead) > 0 { lookahead = breakdown_lookahead(p,lookahead,ERROR_STATE); }
    recover(p,version,lookahead);
}

fn insert_missing_token(p: Parser&, version: i64, position: Length, lookahead: u64) -> bool {
    let state = stack_state(p.s,version);
    let leaf_symbol = subtree_leaf_symbol(p.f,lookahead);
    for symbol in 1..p.lang.token_count {
        let next = language::next_state(p.lang,state,symbol);
        if next == 0 || next == state || !language::has_reduce_action(p.lang,next,leaf_symbol) { continue; }
        // Outside of the included ranges the token belongs at the start of
        // the next one.
        lexer_reset(p.lexer,position);
        mark_end(p.lexer);
        let padding = length_sub(p.lexer.token_end,position);
        let lookahead_bytes = subtree_total_bytes(p.f,lookahead)+subtree_lookahead_bytes(p.f,lookahead);
        let copy = copy_version(p.s,p.f,version);
        let missing = new_leaf(p.f,p.lang,symbol,padding,Length {},lookahead_bytes,0,MISSING);
        stack_push(p.s,p.f,copy,missing,false,next);
        if all_potential_reductions(p,copy,leaf_symbol) { return true; }
    }
    false
}

// ---- the main loop -------------------------------------------------------

// Process one token with a version. Returns false if the parse has to stop.
fn advance_version(p: Parser&, version: i64, allow_reuse: bool) -> bool {
    var state = stack_state(p.s,version);
    let position = stack_position(p.s,version).bytes;
    let last_token = p.s.heads[version].last_external_token;
    var entry = language::TableEntry {};
    var lookahead: u64 = 0;
    if allow_reuse { lookahead = reuse_node(p,version,state,position,last_token,entry); }
    let reused = lookahead != 0;
    if !reused { lookahead = cached_token(p,state,position,last_token,entry); }

    var needs_lex = lookahead == 0;
    loop {
        if needs_lex {
            needs_lex = false;
            lookahead = lex_token(p,version,state);
            if p.cancelled { return false; }
            if lookahead != 0 { set_cached_token(p,position,last_token,lookahead); }
            // Without a token, a nonterminal extra ends here. Its
            // reduction is stored under the end of the file.
            entry = language::table_entry(p.lang,state,subtree_symbol(p.f,lookahead));
        }
        if !check_progress(p,1) {
            release(p.f,lookahead);
            return false;
        }

        // A reduction creates a new version. A shift updates this one and
        // ends the turn.
        var reduced = false;
        var last_reduction = NO_VERSION;
        for i in entry.first..entry.first+entry.count {
            let action = p.lang.parse_actions[i];
            let kind = language::action_type(action);
            if kind == language::REDUCE {
                let created = reduce(p,version,reduction(action),entry.count > 1,lookahead == 0);
                reduced = true;
                if created != NO_VERSION { last_reduction = created; }
                continue;
            }
            if kind == language::SHIFT {
                if language::shift_repetition(action) { continue; }
                shift_action(p,version,state,lookahead,action);
            } else if kind == language::ACCEPT {
                accept(p,version,lookahead);
                return true;
            } else {
                if subtree_child_count(p.f,lookahead) > 0 {
                    lookahead = breakdown_lookahead(p,lookahead,ERROR_STATE);
                }
                recover(p,version,lookahead);
            }
            if reused { reusable_advance(p.reuse,p.f); }
            return true;
        }

        // Go on with the result of the last reduction.
        if last_reduction != NO_VERSION {
            renumber_version(p.s,p.f,last_reduction,version);
            state = stack_state(p.s,version);
            if lookahead == 0 { needs_lex = true; }
            else { entry = language::table_entry(p.lang,state,subtree_leaf_symbol(p.f,lookahead)); }
            continue;
        }
        // Or the reduction was merged into another version.
        if reduced {
            release(p.f,lookahead);
            halt(p.s,version);
            return true;
        }

        if becomes_word(p,state,lookahead,entry) {
            lookahead = set_symbol(p.f,p.lang,make_mut(p.f,lookahead),p.lang.keyword_capture_token);
            continue;
        }

        // The subtree before the lookahead may have been reused wrongly.
        if breakdown_top_of_stack(p,version) {
            state = stack_state(p.s,version);
            release(p.f,lookahead);
            needs_lex = true;
            continue;
        }

        // This is an error, but it only matters if no other version can
        // go on.
        pause(p.s,version,lookahead);
        return true;
    }
}

fn shift_action(p: Parser&, version: i64, state: i64, given: u64, action: u64) {
    let extra = language::shift_extra(action);
    var lookahead = given;
    var next = if extra { state } else { language::shift_state(action) };
    if subtree_child_count(p.f,lookahead) > 0 {
        lookahead = breakdown_lookahead(p,lookahead,state);
        next = language::next_state(p.lang,state,subtree_symbol(p.f,lookahead));
    }
    shift(p,version,next,lookahead,extra);
}

// A keyword that is not valid here can still be an ordinary word.
fn becomes_word(p: Parser&, state: i64, lookahead: u64, entry: language::TableEntry&) -> bool {
    let word = p.lang.keyword_capture_token;
    let symbol = subtree_symbol(p.f,lookahead);
    if !has(p.f,lookahead,KEYWORD) || symbol == word || language::is_reserved_word(p.lang,state,symbol) {
        return false;
    }
    entry = language::table_entry(p.lang,state,word);
    entry.count > 0
}

// Order the versions from the most to the least promising, merge equal ones
// and drop those that are clearly worse. Returns the least cost of an error.
fn condense_stack(p: Parser&) -> u32 {
    var min_cost = MAX_BYTE;
    var i = 0;
    while i < version_count(p.s) {
        if is_halted(p.s,i) {
            remove_version(p.s,p.f,i);
            continue;
        }
        let status = version_status(p.s,i);
        if !status.in_error { min_cost = min(min_cost,status.cost); }
        var j = 0;
        while j < i {
            let order = compare_versions(version_status(p.s,j),status);
            if order == TAKE_RIGHT {
                remove_version(p.s,p.f,j);
                i -= 1;
                continue;
            }
            if order == TAKE_LEFT {
                remove_version(p.s,p.f,i);
                i -= 1;
                break;
            }
            if merge_versions(p.s,p.f,j,i) {
                i -= 1;
                break;
            }
            if order == PREFER_RIGHT { swap_versions(p.s,i,j); }
            j += 1;
        }
        i += 1;
    }
    while version_count(p.s) > MAX_VERSIONS { remove_version(p.s,p.f,MAX_VERSIONS); }
    resume_best_version(p,min_cost)
}

// If the best version is paused, start its error recovery. Other paused
// versions are removed.
fn resume_best_version(p: Parser&, given_cost: u32) -> u32 {
    var min_cost = given_cost;
    var found = false;
    var i = 0;
    var count = version_count(p.s);
    while i < count {
        if !is_paused(p.s,i) { found = true; }
        else if !found && p.accept_count < MAX_VERSIONS {
            min_cost = stack_error_cost(p.s,i);
            handle_error(p,i,resume(p.s,i));
            found = true;
        } else {
            remove_version(p.s,p.f,i);
            count -= 1;
            continue;
        }
        i += 1;
    }
    min_cost
}

// Advance all versions in turn until one has reached the end.
fn run_versions(p: Parser&) {
    var last_position: u32 = 0;
    loop {
        var position: u32 = 0;
        var count = version_count(p.s);
        var version = 0;
        while version < count {
            while is_active(p.s,version) {
                if !advance_version(p,version,count == 1) { return; }
                position = stack_position(p.s,version).bytes;
                if position > last_position || (version > 0 && position == last_position) {
                    last_position = position;
                    break;
                }
            }
            version += 1;
            count = version_count(p.s);
        }
        let min_cost = condense_stack(p);
        // Drop the other versions, which may share parts of the finished
        // tree. Balancing only changes subtrees without other owners.
        if p.finished != 0 && subtree_error_cost(p.f,p.finished) < min_cost {
            clear_stack(p.s,p.f);
            return;
        }
        while p.difference < p.w.differences.len &&
              p.w.differences[p.difference].end_byte <= position { p.difference += 1; }
        if count == 0 { return; }
    }
}

// Repetitions come out of the parser as left-recursive chains. Make those
// that belong to this tree alone into balanced ones.
fn balance_tree(p: Parser&) -> bool {
    p.w.balance.clear();
    push_unshared_parent(p,p.finished);
    while p.w.balance.len > 0 {
        if !check_progress(p,1) { return false; }
        let t = p.w.balance[p.w.balance.len-1];
        if !balance_chain(p,t) { return false; }
        p.w.balance.pop();
        for child in subtree_children(p.f,t) { push_unshared_parent(p,child); }
    }
    true
}

fn push_unshared_parent(p: Parser&, t: u64) {
    if subtree_child_count(p.f,t) > 0 && p.f.nodes[t >> 1].refs == 1 { p.w.balance.push(t); }
}

fn balance_chain(p: Parser&, t: u64) -> bool {
    if subtree_repeat_depth(p.f,t) == 0 { return true; }
    let children = subtree_children(p.f,t);
    var left = subtree_repeat_depth(p.f,children[0])-subtree_repeat_depth(p.f,children[children.len-1]);
    if left <= 0 { return true; }
    var i = left/2;
    while i > 0 {
        compress(p.f,p.lang,t,i,p.w.balance);
        left -= i;
        if !check_progress(p,max((i >> 4) & 255,1)) { return false; }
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
    out.ranges.clear();
    if ranges.len > 0 { out.ranges.append(ranges); }
    else { out.ranges.push(Range { end_byte: MAX_BYTE, end: Point { row: MAX_BYTE, column: MAX_BYTE }, .. }); }

    var stack = Stack {};
    var scratch = Scratch {};
    var old_nodes = ReusableNode {};
    clear_stack(stack,f);
    var p = Parser {
        lang: lang, f: f, s: stack, w: scratch, reuse: old_nodes,
        lexer: Lexer { source: source, ranges: out.ranges, chunk: source.head[..0], .. }, ..
    };
    lexer_goto(p.lexer,Length {});
    if old {
        range_differences(old.ranges,out.ranges,scratch.differences);
        reset_reusable(old_nodes,f,tree_root(f,old));
    }
    run_versions(p);
    let ok = !p.cancelled && p.finished != 0 && balance_tree(p) && !source_expired(source);

    set_cached_token(p,0,0,0);
    for head in stack.heads { delete_head(stack,f,head); }
    if ok { set_tree_root(f,out,p.finished); } else { release(f,p.finished); }
    ok
}
