// Resolve the language and command options for toggle_comments_impl
// from helix-term/src/commands.rs. Comment edits live in core.comment.
namespace hx;

import std;
import core.syntax.layer_range;
import core.comment;
import core.comment.tokens;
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
        if lang.has_comments { line = id; }
        if lang.has_blocks { blocks = id; }
    }
    if line >= 0 { return line; }
    if blocks >= 0 { return blocks; }
    return document;
}

fn toggle_comments(text: const u8[:], ranges: const Range[:], primary: i64, cmd: const u8[:],
                   language: i64, t: Transaction&, revision: i64 = -1) {
    let pos = cursor(text,ranges[primary]);
    let id = comment_language(text,pos,language,revision);
    let lang = syntax::language(id);
    let found,matched = comment_match(text,line_start(text,pos),lang.comment_tokens);
    let style = CommentStyle {
        line: if matched { found } else { lang.comment }, has_line: lang.comment_tokens.len > 0,
        blocks: lang.block_tokens, has_blocks: lang.has_blocks
    };
    comment_command(text,ranges,cmd,style,t);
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
    var first = LineCursor {};
    for r in ranges {
        let fresh = seek_line(text,first,lo(r),revision);
        if first.lf >= text.len { break; }
        // Every selection joins at least one following line. Repeated
        // cursors in the same source line need only that first join.
        // A later range can still extend across additional boundaries.
        if !fresh && hi(r) <= first.lf+1 { continue; }
        let id = join_language(tree,text,first.start,language);
        let tokens = if id < 0 { "" } else { syntax::language(id).comment_tokens };
        let begin = join_skip(text,first.start,first.end);
        var current = text[begin..begin+max(0,comments::leader(text[begin..],tokens))];
        var row = first;
        while row.lf < text.len {
            let from = row.end;
            let _ = seek_line(text,row,row.lf+1,revision);
            var to = join_skip(text,row.start,row.end);
            let length = comments::leader(text[to..],tokens);
            if length >= 0 {
                let token = text[to..to+length];
                if token == current { to = join_skip(text,to+length,row.end); }
                else { current = token; }
            }
            if from > previous {
                previous = from;
                let space = to < row.end;
                if select_space && space {
                    if !edit_fits(t,1,1) { return; }
                    t.selection.push(point(from+t.offset));
                }
                // A run of blank rows is one contiguous deletion. Apply
                // the same merge as prepare() before storing more edits.
                let last = t.edits.len-1;
                if !space && last >= 0 && t.edits[last].end == from && t.edits[last].a == t.edits[last].b {
                    t.edits[last].end = to;
                    t.offset -= to-from;
                } else {
                    change(t,from,to,if space { " " } else { "" });
                    if t.failure != EditFailure.None { return; }
                }
            }
            if hi(r) <= row.lf+1 { break; }
        }
    }
    if t.selection.len > 0 { t.primary = 0; }
}
