// Resolve the language and command options for toggle_comments_impl
// from helix-term/src/commands.rs. Comment edits live in core.comment.
namespace hx;

import std;
import core.comment;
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
