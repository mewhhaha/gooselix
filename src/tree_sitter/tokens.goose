// Where the parser gets its tokens from: the old tree, the last token, an
// external scanner or the generated lexer. From Tree-sitter's parser.c, see
// LICENSE-tree-sitter.
namespace sitter;

import std;
import tree_sitter.language;
import tree_sitter.length;
import tree_sitter.lexer;
import tree_sitter.lex;
import tree_sitter.vm;
import tree_sitter.external;
import tree_sitter.scanners.ports;
import tree_sitter.subtree;
import tree_sitter.stack;
import tree_sitter.reuse;
import tree_sitter.changed_ranges;
import tree_sitter.parse_state;
import tree_sitter.repetition;

fn can_reuse_first_leaf(p: Parser&, state: i64, t: u64, entry: i64) -> bool {
    let symbol = subtree_leaf_symbol(p.f,t);
    let mode = language::lex_mode_for_state(p.lang,state);
    // At the end of a nonterminal extra the parser reduces without a
    // token. It has to do the same when it parses again.
    if mode.lex_state == language::NO_LEX_STATE { return false; }

    let leaf_mode = language::lex_mode_for_state(p.lang,subtree_leaf_parse_state(p.f,t));
    // The token was read in a state that accepts the same tokens.
    if language::action_count(p.lang,entry) > 0 && mode == leaf_mode &&
       (symbol != p.lang.keyword_capture_token ||
        (!has(p.f,t,KEYWORD) && begins_in(p.f,t,state))) { return true; }

    if subtree_size(p.f,t).bytes == 0 && symbol != language::END { return false; }
    // Nothing else that is valid here may conflict with it.
    mode.external_lex_state == 0 && language::entry_reusable(p.lang.parse_actions[entry])
}

fn cached_token(p: Parser&, state: i64, position: u32, last_token: u64, entry: i64&) -> u64 {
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
              entry: i64&) -> u64 {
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
        if has(p.f,t,HAS_CHANGES|MISSING) || !is_whole(p.f,t) || is_error(p.f,t) ||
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
    let start .= p.s.nodes[p.s.heads[version].node].position;
    let last_token = p.s.heads[version].last_external_token;
    let l .= p.lexer;
    var error_mode = state == ERROR_STATE;
    var skipped = false;
    var error_start = Length {};
    var error_end = Length {};
    var lookahead_end: u32 = 0;
    var external = ExternalToken {};
    var at = Length {};
    lexer_reset(l,start);
    loop {
        copy_length(at,l.position);
        let column = l.column;
        if mode.external_lex_state != 0 {
            lexer_start(l);
            external = scan_external(p,last_token,mode.external_lex_state,lookahead_end);
            if p.cancelled { return 0; }
            if external.found && (l.token_end.bytes > at.bytes || external.changed ||
                                  !may_loop(p,version,state,error_mode)) { break; }
            external.found = false;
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
            copy_length(error_start,l.token_start);
            copy_length(error_end,l.token_start);
        }
        if l.position.bytes == error_end.bytes {
            if eof(l) { break; }
            advance(l,false);
        }
        copy_length(error_end,l.position);
    }
    if skipped {
        let padding = length_sub(error_start,start);
        let size = length_sub(error_end,error_start);
        return new_error(p.f,p.lang,padding,size,lookahead_end-error_end.bytes,state);
    }
    if external.found { return external_token(p,start,lookahead_end,state,last_token,external); }
    internal_token(p,start,lookahead_end,state)
}

struct ExternalToken { found: bool = false, state_len: i64 = 0, changed: bool = false }

// Run the external scanner from the state after the last external token.
fn scan_external(p: Parser&, last_token: u64, external_lex_state: i64, lookahead_end: u32&) -> ExternalToken {
    let previous = scanner_state_bytes(p.f,last_token);
    if p.lang.scan_port != ports::MACHINE { return scan_with_port(p,previous,external_lex_state,lookahead_end); }
    scanner::deserialize(p.lang,p.scanner,previous);
    let found = scanner::scan(p.lang,p.scanner,p.lexer,external_lex_state);
    lexer_finish(p.lexer,lookahead_end);
    var len = 0;
    if found { len = scanner::serialize(p.lang,p.scanner,p.w.scanner_state); }
    if p.scanner.failed || (found && p.lexer.result_symbol >= p.lang.external_token_count) { p.cancelled = true; }
    ExternalToken { found: found, state_len: len, changed: p.w.scanner_state[..len] != previous }
}

// The same in a function of its own. In the one above it would slow down the
// tokens of all grammars.
fn scan_with_port(p: Parser&, previous: const u8[:], external_lex_state: i64, lookahead_end: u32&) -> ExternalToken {
    let port = p.lang.scan_port;
    let count = p.lang.external_token_count;
    external::deserialize(port,previous);
    let found = external::scan(port,p.lexer,p.lang.external_states[external_lex_state*count..][..count]);
    lexer_finish(p.lexer,lookahead_end);
    let len = if found { external::serialize(port,p.w.scanner_state) } else { 0 };
    if len < 0 { p.cancelled = true; return ExternalToken {}; }
    ExternalToken { found: found, state_len: len, changed: p.w.scanner_state[..len] != previous }
}

// An empty token that leaves the scanner as it was can come again without
// end. That is so while recovering, where a scanner may return anything,
// and for extra tokens, which leave the parse state as it was too.
fn may_loop(p: Parser&, version: i64, state: i64, error_mode: bool) -> bool {
    let symbol = p.lang.external_symbol_map[p.lexer.result_symbol];
    error_mode || !has_advanced_since_error(p.s,p.f,version) || language::next_state(p.lang,state,symbol) == state
}

fn external_token(p: Parser&, start: const Length&, lookahead_end: u32, state: i64, last_token: u64,
                  external: ExternalToken) -> u64 {
    let l .= p.lexer;
    var flags = EXTERNAL_TOKENS;
    if external.changed { flags |= EXTERNAL_STATE_CHANGE; }
    if l.did_get_column { flags |= DEPENDS_ON_COLUMN; }
    var padding = Length {};
    var size = Length {};
    set_difference(padding,l.token_start,start);
    set_difference(size,l.token_end,l.token_start);
    let symbol: i64 = p.lang.external_symbol_map[l.result_symbol];
    let t = new_leaf(p.f,p.lang,symbol,padding,size,lookahead_end-l.token_end.bytes,state,flags);
    if external.changed { set_scanner_state(p.f,t,p.w.scanner_state[..external.state_len]); }
    else { share_scanner_state(p.f,t,last_token); }
    t
}

fn internal_token(p: Parser&, start: const Length&, lookahead_end: u32, state: i64) -> u64 {
    let l .= p.lexer;
    var padding = Length {};
    var size = Length {};
    set_difference(padding,l.token_start,start);
    set_difference(size,l.token_end,l.token_start);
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
            let joins = version_count(p.s) == 1 && joins_parts(p.f,p.lang,parent);
            for i in subtree_child_count(p.f,parent) {
                let child = subtree_child(p.f,parent,i);
                pending = subtree_child_count(p.f,child) > 0;
                if joins && i > 0 && !has(p.f,child,EXTRA) { state = join_last_parts(p,child); }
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

// If the parts of a repetition had been reused one by one, only the last would
// be apart on the stack. So join the last two if this child goes on with it.
// Returns the new state.
fn join_last_parts(p: Parser&, child: u64) -> i64 {
    let state = stack_state(p.s,0);
    let entry = language::table_entry(p.lang,state,subtree_leaf_symbol(p.f,child));
    if language::repeats(p.lang,entry) { reduce_in_place(p,reduction(p.lang.parse_actions[entry+1]),true,false); }
    stack_state(p.s,0)
}

// Descend into a reused lookahead that was not made for this state. With
// several versions, go down to single items, since versions can meet after
// each of them and the first to do so matters.
fn breakdown_lookahead(p: Parser&, lookahead: u64, state: i64) -> u64 {
    var t = reusable_tree(p.reuse);
    var descended = false;
    let alone = version_count(p.s) == 1;
    while subtree_child_count(p.f,t) > 0 && (!begins_in(p.f,t,state) || (!alone && is_fragile(p.f,t))) {
        reusable_descend(p.reuse,p.f);
        t = reusable_tree(p.reuse);
        descended = true;
    }
    if !descended { return lookahead; }
    retain(p.f,t);
    release(p.f,lookahead);
    t
}
