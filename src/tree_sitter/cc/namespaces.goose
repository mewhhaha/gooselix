// Namespaces have no effect here: a scanner is one unit whose names do not
// collide. This removes them from the tokens before C++ is parsed.
namespace cc;
import std;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;

fn next_is(u: const Unit&, at: i64, word: i64) -> bool { at < u.tokens.len && is_punctuator(u.tokens[at], word) }
fn next_name(u: const Unit&, at: i64) -> bool { at < u.tokens.len && u.tokens[at].kind == NAME }

fn is_language(u: const Unit&, at: i64) -> bool {
    is_name(u.tokens[at], KW_EXTERN) && at+1 < u.tokens.len && u.tokens[at+1].kind == STRING
}

fn flatten_namespaces(u: Unit&) {
    var known: bool[>..] = [];
    let library = intern_name(u, "std");
    known.resize(u.words.len, false);
    known[library] = true;
    for token, i in u.tokens {
        if is_name(token, KW_NAMESPACE) && next_name(u, i+1) { known[u.tokens[i+1].word] = true; }
    }
    // Whether each open brace is one to drop.
    var braces: bool[>..<] = [];
    var kept = 0;
    var at = 0;
    while at < u.tokens.len {
        let token = u.tokens[at];
        if is_name(token, KW_NAMESPACE) || is_language(u, at) {
            // `namespace a::b {`, or just `extern "C"` before a declaration.
            at += 1;
            while next_name(u, at) && !is_language(u, at-1) || next_is(u, at, SCOPE) { at += 1; }
            if u.tokens[at].kind == STRING { at += 1; }
            if next_is(u, at, '{') { braces.push(true); at += 1; }
            continue;
        }
        if is_name(token, KW_USING) {
            var past = at;
            var is_alias = false;
            while past < u.tokens.len && !next_is(u, past, ';') { if next_is(u, past, '=') { is_alias = true; } past += 1; }
            if !is_alias { at = past+1; continue; }
        }
        if token.kind == NAME && known[token.word] && next_is(u, at+1, SCOPE) {
            at += 2;
            if at < u.tokens.len { u.tokens[at].flags |= QUALIFIED; }
            continue;
        }
        // `::name` at the start of a name.
        if next_is(u, at, SCOPE) && (kept == 0 || (u.tokens[kept-1].kind != NAME && !next_is(u, kept-1, '>'))) { at += 1; continue; }
        at += 1;
        if token.kind == PUNCTUATION && token.word == '{' { braces.push(false); }
        if token.kind == PUNCTUATION && token.word == '}' && braces.len > 0 {
            let drops = braces[braces.len-1];
            braces.pop_n(1);
            if drops { continue; }
        }
        u.tokens[kept] = token;
        kept += 1;
    }
    u.tokens.pop_n(u.tokens.len-kept);
}
