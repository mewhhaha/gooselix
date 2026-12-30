// Resolve the language and command options for toggle_comments_impl
// from helix-term/src/commands.rs. Comment edits live in core.comment.
namespace hx;

import std;
import core.syntax.layer_range;
import core.comment;
import core.graphemes;
import core.indent.query;
import core.line_ending;
import core.selection;
import core.syntax;
import core.syntax.config;
import core.syntax.layers;
import core.syntax.transport;
import core.syntax.tree_sitter;
import core.transaction;

fn comment_language(text: const u8[:], pos: i64, document: i64, revision: i64 = -1) -> i64 {
    if ts::active.len == 0 || text.len == 0 { return document; }
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    if !ts::layers(ts::active,text,pos,min(pos+1,text.len),revision,layers,spans,true) { return document; }
    // A nested documentation layer may have no token of its own.
    // Prefer the deepest layer with a line token, then a block token.
    var line = -1;
    var blocks = -1;
    for layer in layers {
        if !layer_contains(layer,spans,pos) { continue; }
        let id = syntax::language_id(layer.language);
        if id < 0 { continue; }
        let lang = syntax::language(id);
        if lang.comment_tokens.len > 0 { line = id; }
        if lang.block_start.len > 0 { blocks = id; }
    }
    if line >= 0 { return line; }
    if blocks >= 0 { return blocks; }
    return document;
}

fn toggle_comments(text: const u8[:], ranges: const Range[:], primary: i64, cmd: const u8[:],
                   language: i64, t: Transaction&, revision: i64 = -1) {
    let pos = cursor(text,ranges[primary]);
    let id = comment_language(text,pos,language,revision);
    if id < 0 {
        comment_command(text,ranges,cmd,"","","","",t);
        return;
    }
    let lang = syntax::language(id);
    let found = get_comment_token(text,line_start(text,pos),lang.comment_tokens);
    let line = if found.len > 0 { found } else { lang.comment };
    comment_command(text,ranges,cmd,line,lang.block_start,lang.block_end,lang.block_tokens,t);
}

// Unlike comment toggling, J resolves the layer at the first byte of
// each selection's opening line and uses just that language's tokens.
fn join_language(tree: IndentTree&, text: const u8[:], start: i64, fallback: i64) -> i64 {
    if !prepare_indent_layers(tree,text,start) { return fallback; }
    let selected = layer_for_range(tree.layers,tree.spans,start,start);
    return syntax::language_id(tree.layers[selected].language);
}

fn join_skip(text: const u8[:], start: i64, end: i64) -> i64 {
    var p = start;
    while p < end && (text[p] == ' ' || text[p] == '\t') { p += 1; }
    return if p == text.len { start } else { p };
}

fn join_selections(text: const u8[:], ranges: const Range[:], language: i64, select_space: bool,
                   t: Transaction&, revision: i64 = -1) {
    var tree = IndentTree { revision: revision, .. };
    var previous = -1;
    for r in ranges {
        var start = line_start(text,lo(r));
        let last = line_start(text,max(lo(r),prev_grapheme(text,hi(r))));
        let stop = if start == last { next_line(text,start) } else { last };
        let id = join_language(tree,text,start,language);
        let tokens = if id < 0 { "" } else { syntax::language(id).comment_tokens };
        var end = line_end(text,start);
        var current = comment_leader(text,join_skip(text,start,end),end,tokens);
        while start < stop {
            let from = end;
            start = next_line(text,end);
            if from == start { break; }
            end = line_end(text,start);
            var to = join_skip(text,start,end);
            let token = comment_leader(text,to,end,tokens);
            if token.len > 0 {
                if token == current { to = join_skip(text,to+token.len,end); }
                else { current = token; }
            }
            // Multiple point selections on the same line request one join.
            if from <= previous { continue; }
            previous = from;
            if select_space && to < end { t.selection.push(point(from+t.offset)); }
            change(t,from,to,if to < end { " " } else { "" });
        }
    }
    if t.selection.len > 0 { t.primary = 0; }
}
