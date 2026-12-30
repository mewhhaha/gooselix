// Large-file equivalent of core.structure's declaration scan. Keep the
// nesting depth and incomplete declarations instead of allocating a syntax
// node for every token when no native tags query is installed.
namespace tag_fallback;

import core.structure;
import platform.linux;

enum Phase { Header, Block, Indented }

struct Pending {
    index: i64,
    depth: i64,
    indent: i64,
    python: bool,
    phase: Phase = Phase.Header,
}

fn skip_space(text: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < text.len && hx::char_is_space(hx::char_at(text, p)) { p = hx::next_char(text, p); }
    p
}

fn word_end(text: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < text.len && hx::char_is_word(hx::char_at(text, p)) { p = hx::next_char(text, p); }
    p
}

fn declaration_name(text: const u8[:], at: i64, function: bool) -> i64, i64 {
    var first = skip_space(text, at);
    if function && first < text.len && text[first] == '(' {
        // Go receivers precede the method name.
        let end = find(text[first..], ")");
        if end < 0 { return first, first; }
        first = skip_space(text, first + end + 1);
    }
    var past = word_end(text, first);
    if text[first..past] == "mut" {
        first = skip_space(text, past);
        past = word_end(text, first);
    }
    return first, past;
}

fn symbols(text: const u8[:], out: hx::Symbol[>..]&) {
    var stack: Pending[>..] = [];
    var p = 0;
    var check = 0;
    var depth = 0;
    var prefix = -1;
    var line = 0;
    var indent = 0;
    var new_line = true;
    var last = 0;
    while p < text.len {
        if p >= check {
            if ts::cancelled() || out.len >= unix::document_limit() / 64 { return; }
            check = p + 65536;
        }
        let ch, next = hx::decode_char(text, p);
        if hx::char_is_space(ch) {
            if ch == '\n' { line = next; new_line = true; prefix = -1; }
            p = next;
            continue;
        }
        let following = hx::char_at(text, next);
        if ch == '/' && (following == '/' || following == '*') ||
           ch == '#' && following != '[' && following != '!' {
            p = if ch == '/' && following == '*' { hx::block_comment_end(text, p) }
                else { hx::line_end(text, p) };
            prefix = -1;
            continue;
        }
        if new_line {
            indent = p - line;
            new_line = false;
            while stack.len > 0 {
                let pending = stack[stack.len - 1];
                if pending.depth != depth || pending.phase == Phase.Block { break; }
                if pending.phase == Phase.Indented {
                    if indent > pending.indent { break; }
                } else if out[pending.index].kind != 'e' || ch == '=' || (last > 0 && text[last-1] == '=') {
                    break;
                }
                out[pending.index].end = last;
                stack.pop_n(1);
            }
        }
        if ch == '"' || ch == 96 || ch == '\'' && hx::apostrophe_literal(text, p) {
            let close = hx::quote_end(text, p, ch);
            if close >= 0 {
                p = hx::next_char(text, close);
                prefix = -1;
                last = p;
                continue;
            }
        }
        if hx::char_is_word(ch) {
            let end = word_end(text, p);
            let word = text[p..end];
            let kind = hx::declaration_kind(word);
            if kind != hx::NodeKind.Token {
                let is_function = kind == hx::NodeKind.Function;
                let name, past = declaration_name(text, end, is_function);
                if past > name {
                    let k = if is_function { 'f' } else if kind == hx::NodeKind.Class { 't' } else { 'e' };
                    let start = if prefix >= 0 { prefix } else { p };
                    stack.push(Pending { index: out.len, depth: depth, indent: indent,
                                         python: word == "def" || word == "class", .. });
                    out.push(hx::Symbol { start, past, name, past, k });
                    if out.len >= unix::document_limit() / 64 { return; }
                    prefix = -1;
                    p = past;
                    last = p;
                    continue;
                }
            }
            if word == "pub" || word == "async" || word == "export" ||
               word == "public" || word == "private" || word == "protected" {
                if prefix < 0 { prefix = p; }
            } else { prefix = -1; }
            p = end;
            last = p;
            continue;
        }
        prefix = -1;
        if ch == '}' || ch == ')' || ch == ']' {
            depth = max(0, depth - 1);
            while stack.len > 0 {
                let pending = stack[stack.len-1];
                if pending.depth < depth { break; }
                if pending.depth == depth && (pending.phase != Phase.Block || ch != '}') { break; }
                out[pending.index].end = if pending.depth == depth { next } else { last };
                stack.pop_n(1);
            }
        }
        if stack.len > 0 {
            let top = stack.len - 1;
            let pending = stack[top];
            if pending.depth == depth && pending.phase == Phase.Header {
                if ch == ';' {
                    out[pending.index].end = next;
                    stack.pop_n(1);
                } else if ch == '{' && out[pending.index].kind != 'e' { stack[top].phase = Phase.Block; }
                else if ch == ':' && pending.python { stack[top].phase = Phase.Indented; }
            }
        }
        if ch == '{' || ch == '(' || ch == '[' { depth++; }
        p = next;
        last = p;
    }
    for pending in stack { out[pending.index].end = max(out[pending.index].end, last); }
}
