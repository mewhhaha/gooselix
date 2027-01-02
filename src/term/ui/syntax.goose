// Highlighting for the viewport when no parser is installed. Literals and
// builtin names come from Helix's language queries. The lexer carries block
// comments, string delimiters and bracket depth across visual boundaries.
namespace tui;
import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.match_brackets;
import core.object;
import tree_sitter.motions;
import core.syntax.recognized;
import core.syntax;
import core.syntax.highlighter;
import core.syntax.layers;
import core.syntax.layer_map;
import core.syntax.transport;
import core.syntax.tree_sitter;
import tui.queries;
import tui.buffer;
import term.ui.formatter;

struct Lexer {
    id: i64,
    name: const u8[:],
    query: i64,
    comment: const u8[:],
    open: const u8[:],
    close: const u8[:],
    html: bool,
    data: bool,
    markdown: bool,
    diff: bool,
    rainbow: bool,
}

// A user-defined language without a parser is shown like plain text.
fn has_colors(id: i64) -> bool { id == GOOSE_LANGUAGE || syntax::recognized(id) }

// A few screens of long lines.
const MAX_LINES_AHEAD = 32768;
// How long a frame waits for the colors of a document. An edit or a short
// scroll first shows the colors from before. Without any, one frame waits
// longer rather than flicker.
const COLORED_NS = 4000000;
const PLAIN_NS = 100000000;
// Enough for a jump, unless the parser has to read the whole document again.
const JUMP_NS = 10000000;
const LEXER_NS = 4000000;
// A popup shows the colors of the lexer until its parser is ready.
const POPUP_NS = 30000000;
const LEXED_NS = 400000000;

// EditorView::highlight_focused_view_elements. Only a syntax tree can tell
// that a brace in a string or comment does not close a block in its parent.
// Fetch a branch at the cursor so a redraw never needs the whole tree.
fn document_match(f: const Frame&, path: const u8[:], text: const u8[:],
                  at: i64, opts: const Options&) -> i64 {
    if !opts.syntax || at < 0 || at >= text.len || !hx::is_valid_pair(hx::char_at(text, at)) ||
       scope_exact(f.theme, "ui.cursor.match") < 0 { return -1; }
    let id = if opts.language == AUTO_LANGUAGE { syntax::detect(path, text) } else { opts.language };
    let language = if id == GOOSE_LANGUAGE { "goose" } else { syntax::language_name(id) };
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    ts::be_patient(opts.revision, COLORED_NS);
    defer { ts::impatient(); }
    if !ts::available(language) ||
       !ts::layers(language, text, at, hx::next_char(text, at), opts.revision, layers, spans) { return -1; }
    var index = 0;
    for layer, i in layers { if layer.parent == index && hx::layer_contains(layer, spans, at) { index = i; } }
    while index >= 0 {
        let origin = layers[index].start;
        var question: u8[>..] = [];
        for n in tsworker::encode(tsworker::Question { motion: tsworker::Motion.Bracket, .. }) { ts::put_u32(question, n); }
        for _ in 2 { ts::put_u32(question, at-origin); }
        let source = ts::layer_source(layers[index], spans, text, opts.revision);
        if ts::request(source, ts::Ask.Motions, question) {
            var r = ts::Read {};
            return if ts::number(r) > 0 { origin+ts::number(r) } else { -1 };
        }
        index = layers[index].parent;
    }
    -1
}

fn lexer(queries: captures::Index&, path: const u8[:], text: const u8[:],
         selected: i64, rainbow: bool) -> Lexer {
    let id = if selected == AUTO_LANGUAGE { syntax::detect(path, text) } else { selected };
    let profile = syntax::language_name(id);
    let goose = id == GOOSE_LANGUAGE || (id < 0 && ends_with(path, ".goose")) || profile == "goose";
    let name: const u8[:] = if goose { "goose" } else { profile };
    let html = name == "html" || name == "xml" || name == "vue" || name == "svelte";
    let query = captures::compile(queries, name);
    let comment: const u8[:] = if goose { "//" } else if id >= 0 { syntax::language(id).comment } else { "" };
    let open: const u8[:] = if goose { "/*" } else if html { "<!--" }
        else if id >= 0 { syntax::language(id).block_start } else { "" };
    let close: const u8[:] = if goose { "*/" } else if html { "-->" }
        else if id >= 0 { syntax::language(id).block_end } else { "" };
    Lexer {
        id: if goose && id < 0 { GOOSE_LANGUAGE } else { id }, name: name, query: query, comment: comment, open: open, close: close,
        html: html, data: name == "json" || name == "jsonc" || name == "toml" ||
            name == "yaml" || name == "css" || name == "scss" || name == "ini",
        markdown: name == "markdown" || name == "markdown-rustdoc" || name == "quarto",
        diff: name == "diff" || name == "git-rebase",
        rainbow: rainbow
    }
}

fn token_style(f: Frame&, start: i64, end: i64, scope: const u8[:]) {
    if scope.len == 0 || end <= start || (protocol.uncolored && !starts_with(scope, "rainbow.")) { return; }
    let style = get_style(f.theme, scope);
    if style == (Style {}) { return; }
    let n = f.syntax_spans.len;
    if n > 0 && f.syntax_spans[n - 1].end == start && f.syntax_spans[n - 1].style == style {
        f.syntax_spans[n - 1].end = end;
    } else {
        f.syntax_spans.push(Highlight { start: start, end: end, style: style, order: n });
    }
}

fn plain_word(b: u8) -> bool { b == '_' || ascii::is_alnum(b) }

fn identifier_end(text: const u8[:], start: i64, end: i64) -> i64 {
    var p = start;
    while p < end {
        let c = text[p];
        if plain_word(c) { p += 1; }
        else if c >= 128 && hx::char_is_word(hx::char_at(text, p)) { p = hx::next_char(text, p); }
        else { break; }
    }
    p
}

fn next_nonspace(text: const u8[:], start: i64, end: i64) -> i64 {
    var p = start;
    while p < end && (text[p] == ' ' || text[p] == '\t') { p += 1; }
    p
}

fn ascii_upper(word: const u8[:]) -> bool {
    if word.len == 0 || word[0] < 'A' || word[0] > 'Z' { return false; }
    for c in word { if c >= 'a' && c <= 'z' { return false; } }
    true
}

fn word_scope(index: const captures::Index&, lex: const Lexer&, state: LexicalState,
              word: const u8[:], before: const u8[:], next: i64, prev: i64) -> const u8[:] {
    if lex.html {
        if state.in_tag {
            if prev == '<' || prev == '/' { return "tag"; }
            return "attribute";
        }
        return "";
    }
    if lex.data && (next == '=' || next == ':') { return "variable.other.member"; }
    let literal = captures::scope(index, lex.query, word);
    if literal.len != 0 { return literal; }
    if lex.name == "sql" {
        var lower: u8[..80] = "";
        if word.len <= lower.cap {
            lower.append(word);
            to_lower(lower);
            let name = captures::scope(index, lex.query, lower);
            if name.len != 0 { return name; }
        }
    }
    if word == "true" || word == "false" { return "constant.builtin.boolean"; }
    if word == "null" || word == "nil" { return "constant.builtin"; }
    if word == "self" || word == "this" { return "variable.builtin"; }
    if before == "class" || before == "struct" || before == "type" ||
       before == "enum" || before == "trait" || before == "interface" { return "type.definition"; }
    if before == "import" || before == "use" || before == "namespace" ||
       before == "package" || before == "mod" { return "namespace"; }
    if prev == '@' { return "attribute"; }
    if next == '!' && lex.name == "rust" { return "function.macro"; }
    if next == '(' || before == "fn" || before == "def" || before == "func" || before == "function" {
        if prev == '.' { return "function.method"; }
        return "function";
    }
    if prev == '.' { return "variable.other.member"; }
    if word.len > 1 && ascii_upper(word) { return "constant"; }
    if word[0] >= 'A' && word[0] <= 'Z' { return "type"; }
    if lex.name == "rust" || lex.name == "goose" {
        if word == "bool" || word == "char" || word == "str" || word == "usize" || word == "isize" ||
            ((word[0] == 'i' || word[0] == 'f' || word[0] == 'u') && word.len > 1 && ascii::is_digit(word[1])) {
            return "type.builtin";
        }
    }
    "variable"
}

fn number_end(text: const u8[:], start: i64, end: i64) -> i64, bool {
    var p = start + 1;
    var decimal = false;
    while p < end {
        let c = text[p];
        if plain_word(c) {
            if (c == 'e' || c == 'E') && p + 1 < end && (text[p+1] == '-' || text[p+1] == '+') {
                p += 1;
                decimal = true;
            }
        } else if c == '.' && !decimal && p + 1 < end && ascii::is_digit(text[p+1]) {
            decimal = true;
        } else { break; }
        p += 1;
    }
    return p, decimal;
}

fn block_comment(text: const u8[:], p: i64&, end: i64, lex: const Lexer&, state: LexicalState&) {
    let nested = (lex.name == "rust" || lex.name == "swift" || lex.name == "haskell") && lex.open.len > 0;
    while p < end {
        if starts_with(text[p..end], lex.close) {
            state.comment_depth -= 1;
            p += lex.close.len;
            if state.comment_depth == 0 { return; }
        } else if nested && starts_with(text[p..end], lex.open) {
            p += lex.open.len;
            state.comment_depth += 1;
        } else { p += 1; }
    }
}

fn quoted_string(f: Frame&, text: const u8[:], start: i64, p: i64&, end: i64,
                 lex: const Lexer&, state: LexicalState&, visible: bool, show_from: i64) {
    var part = start;
    let quote = state.quote;
    while p < end {
        let c = text[p];
        if c == '\\' && p + 1 < end {
            if visible && p > show_from { token_style(f, part, p, "string"); }
            let escape = p;
            p = hx::next_char(text, p + 1);
            if visible && p > show_from { token_style(f, escape, p, "constant.character.escape"); }
            part = p;
            continue;
        }
        if c == quote {
            if !state.triple { p += 1; state.quote = 0; break; }
            if p + 2 < end && text[p + 1] == quote && text[p + 2] == quote {
                p += 3;
                state.quote = 0;
                state.triple = false;
                break;
            }
        }
        p += 1;
    }
    if !state.triple && quote != 96 && lex.name != "rust" && lex.name != "bash" { state.quote = 0; }
    if visible && p > show_from {
        let next = next_nonspace(text, p, end);
        if lex.data && next < end && (text[next] == ':' || text[next] == '=') {
            token_style(f, part, p, "variable.other.member");
        } else if quote == '\'' && (lex.name == "rust" || lex.name == "goose" || lex.name == "c") {
            token_style(f, part, p, "constant.character");
        } else { token_style(f, part, p, "string"); }
    }
}

fn markdown_line(f: Frame&, text: const u8[:], start: i64, end: i64, state: LexicalState&, visible: bool) {
    let pos = next_nonspace(text, start, end);
    let line = text[pos..end];
    if starts_with(line, "~~~") || (line.len >= 3 && line[0] == 96 && line[1] == 96 && line[2] == 96) {
        state.fenced = !state.fenced;
        if visible { token_style(f, pos, end, "markup.raw.block"); }
        return;
    }
    if !visible || line.len == 0 { return; }
    if state.fenced { token_style(f, pos, end, "markup.raw.block"); return; }
    if line[0] == '#' { token_style(f, pos, end, "markup.heading"); return; }
    if line[0] == '>' { token_style(f, pos, end, "markup.quote"); return; }
    if starts_with(line, "- ") || starts_with(line, "* ") || starts_with(line, "+ ") {
        token_style(f, pos, pos+1, "markup.list.unnumbered");
    }
    var p = pos;
    while p < end {
        let c = text[p];
        if c != 96 && c != '*' && c != '_' && c != '[' { p += 1; continue; }
        let count = if c != '[' && p + 1 < end && text[p + 1] == c { 2 } else { 1 };
        let marker = if c == '[' { "]" } else { text[p..p + count] };
        let close = find(text[p + count..end], marker);
        if close <= 0 { p += count; continue; }
        let past = p + count + close + count;
        let name: const u8[:] = if c == 96 { "markup.raw.inline" }
            else if c == '[' { "markup.link.text" }
            else if count == 2 { "markup.bold" } else { "markup.italic" };
        token_style(f, p, past, name);
        p = past;
    }
}

fn lex_line(f: Frame&, text: const u8[:], start: i64, end: i64, lex: const Lexer&,
            state: LexicalState&, visible: bool, show_from: i64 = 0) {
    if lex.markdown { markdown_line(f, text, start, end, state, visible); return; }
    if start >= end { return; }
    if lex.diff {
        if visible {
            if text[start] == '+' { token_style(f, start, end, "diff.plus"); }
            if text[start] == '-' { token_style(f, start, end, "diff.minus"); }
            if text[start] == '@' { token_style(f, start, end, "diff.delta"); }
        }
        return;
    }
    var p = start;
    var before_start = 0;
    var before_end = 0;
    var rainbow: u8[>..] = [];
    while p < end {
        let token = p;
        let c = text[p];
        if state.quote != 0 { quoted_string(f, text, p, p, end, lex, state, visible, show_from); continue; }
        if c <= 32 { p += 1; continue; }
        if state.comment_depth > 0 || (lex.open.len > 0 && lex.close.len > 0 && starts_with(text[p..end], lex.open)) {
            if state.comment_depth == 0 { state.comment_depth = 1; p += lex.open.len; }
            block_comment(text, p, end, lex, state);
            if visible && p > show_from { token_style(f, token, p, "comment.block"); }
            continue;
        }
        if lex.comment.len > 0 && starts_with(text[p..end], lex.comment) {
            if visible { token_style(f, p, end, "comment.line"); }
            return;
        }
        if c == '\'' && lex.name == "rust" && p + 1 < end && plain_word(text[p+1]) &&
           (p + 2 >= end || text[p+2] != '\'') {
            p = identifier_end(text, p + 1, end);
            if visible && p > show_from { token_style(f, token, p, "label"); }
            continue;
        }
        if (c == '"' || c == '\'' || c == 96) && (!lex.html || state.in_tag) {
            state.quote = c;
            state.triple = p + 2 < end && text[p + 1] == c && text[p + 2] == c &&
                (lex.name == "python" || lex.name == "toml" || lex.name == "julia");
            p += if state.triple { 3 } else { 1 };
            quoted_string(f, text, token, p, end, lex, state, visible, show_from);
            before_end = before_start;
            continue;
        }
        if lex.html {
            if c == '<' { state.in_tag = true; }
            if c == '>' { state.in_tag = false; }
        }
        if ascii::is_digit(c) {
            let stop, decimal = number_end(text, p, end);
            p = stop;
            if visible && p > show_from {
                token_style(f, token, p, if decimal { "constant.numeric.float" } else { "constant.numeric.integer" });
            }
            before_end = before_start;
            continue;
        }
        if plain_word(c) || (c >= 128 && hx::char_is_word(hx::char_at(text, p))) {
            p = identifier_end(text, p, end);
            let word = text[token..p];
            if visible && p > show_from {
                let after = next_nonspace(text, p, end);
                let next: i64 = if after < end { text[after] } else { -1 };
                let prev: i64 = if token > start { text[token - 1] } else { -1 };
                let scope = word_scope(captures::words, lex, state, word, text[before_start..before_end], next, prev);
                token_style(f, token, p, scope);
            }
            before_start = token;
            before_end = p;
            continue;
        }
        p = hx::next_char(text, p);
        before_end = before_start;
        let open = c == '(' || c == '[' || c == '{';
        let close = c == ')' || c == ']' || c == '}';
        if close { state.bracket_depth = max(0, state.bracket_depth - 1); }
        if visible && p > show_from {
            if (open || close) && lex.rainbow && f.theme.rainbow_length > 0 {
                rainbow.clear();
                format(rainbow, "rainbow.", state.bracket_depth % f.theme.rainbow_length);
                token_style(f, token, p, rainbow);
            } else {
                let scope = captures::scope(captures::words, lex.query, text[token..p]);
                if scope.len != 0 { token_style(f, token, p, scope); }
                else if open || close { token_style(f, token, p, "punctuation.bracket"); }
                else if c == ',' || c == '.' || c == ';' || c == ':' { token_style(f, token, p, "punctuation.delimiter"); }
                else if c < 128 { token_style(f, token, p, "operator"); }
            }
        }
        if open { state.bracket_depth += 1; }
    }
}

// Keep temporary preview identities separate from real document
// revisions. A path alone is insufficient for unsaved document text.
var preview_serial: i64 = ts::PREVIEW_REVISION_BASE;

fn next_preview_revision() -> i64 {
    preview_serial += 1;
    preview_serial
}

// Examples in popups come and go too fast for a stored copy. The same text
// gets the same number, in the upper half of the preview revisions.
fn fragment_revision(text: const u8[:]) -> i64 {
    var hash: u64 = 14695981039346656037;
    for ch in text { hash = (hash ^ ch)*1099511628211; }
    ts::PREVIEW_REVISION_BASE/2*3+(hash >> 3) as i64
}

fn preview_revision(f: Frame&, text: const u8[:]) -> i64 {
    if text.len > 1048576 { return -1; }
    if f.preview_source != text {
        f.preview_revision = next_preview_revision();
        f.preview_source.clear();
        f.preview_source.append(text);
    }
    f.preview_revision
}

// Where a byte of an older text is now. Text typed at the end of a word
// takes the color of that word.
fn carried_byte(at: i64, edits: const ts::SourceEdit[:]) -> i64 {
    var pos = at;
    for &edit in edits {
        if pos >= edit.old_size-edit.tail { pos += edit.size-edit.old_size; }
        else if pos > edit.first { pos = edit.first; }
    }
    pos
}

// Whether the parser has answered for this document before.
fn known_document(cache: const HighlightCache&, revision: i64, language: i64) -> bool {
    for &entry in cache.entries { if entry.revision == revision && entry.language == language { return true; } }
    false
}

// Find the colors of the same document that cover most of these bytes,
// perhaps from before the last few edits.
fn earlier_colors(cache: const HighlightCache&, revision: i64, language: i64, first: i64, past: i64,
                  size: i64, rainbow: bool) -> i64, i64 {
    var best = -1;
    var covered = 0;
    var edits: ts::SourceEdit[>..] = [];
    for &entry, i in cache.entries {
        if entry.revision < 0 || entry.language != language || entry.rainbow != rainbow { continue; }
        edits.clear();
        if entry.revision != revision && !ts::edits_between(entry.revision, revision, size, edits) { continue; }
        let n = min(carried_byte(entry.past, edits), past)-max(carried_byte(entry.first, edits), first);
        if n > covered || (best >= 0 && n == covered && entry.used > cache.entries[best].used) { covered = n; best = i; }
    }
    return best, covered;
}

fn carry_colors(f: Frame&, slot: i64, revision: i64, size: i64) {
    let entry = f.native_cache.entries[slot];
    var edits: ts::SourceEdit[>..] = [];
    let _ = entry.revision == revision || ts::edits_between(entry.revision, revision, size, edits);
    for h in f.native_cache.spans[entry.start..entry.end] {
        let start = carried_byte(h.start, edits);
        let end = carried_byte(h.end, edits);
        if start < end { f.syntax_spans.push(Highlight { start: start, end: end, style: h.style, order: h.order }); }
    }
}

// Whether to use the lexer until the parser is done, and if that change
// calls for another frame.
fn lexer_due(f: const Frame&, drawing: bool) -> bool {
    f.plain_since > 0 && (drawing || !f.plain_lexed) && clock_ns() >= f.plain_since+LEXED_NS
}

// The lines to color for a pane that shows first..past. When it scrolls, take
// as many again in that direction, so that the next frames need no reply.
fn lines_ahead(cache: const HighlightCache&, text: const u8[:], revision: i64, language: i64,
               first: i64, past: i64) -> i64, i64 {
    let size = past-first;
    if revision < 0 || size > MAX_LINES_AHEAD { return first, past; }
    for &entry in cache.entries {
        if entry.revision != revision || entry.language != language || entry.left != -1 { continue; }
        if entry.first <= first && first < entry.past {
            let end = hx::next_line(text, min(past+size, text.len));
            if end-past <= MAX_LINES_AHEAD { return first, end; }
        } else if entry.first < past && past <= entry.past {
            let start = hx::line_start(text, max(first-size, 0));
            if first-start <= MAX_LINES_AHEAD { return start, past; }
        }
    }
    return first, past;
}

// Colors for a pane of the terminal. If the parser needs more time, use
// earlier ones, or else those parts that are known by now, or that the parser
// sends ahead. The terminal draws the pane again as soon as there is a reply.
fn pane_highlights(f: Frame&, language: i64, text: const u8[:],
                   first: i64, past: i64, opts: const Options&, remember: bool) -> bool {
    let slot, covered = earlier_colors(f.native_cache, opts.revision, language, first, past, text.len+opts.unseen, opts.rainbow_brackets);
    let carry = covered*2 >= past-first;
    let kept = f.syntax_spans.len;
    let waiting = f.plain_since > 0 && f.plain_view == opts.diagnostic_view;
    let limit = if carry || waiting { COLORED_NS }
                else if known_document(f.native_cache, opts.revision, language) { JUMP_NS } else { PLAIN_NS };
    ts::be_patient(opts.revision, limit, first, past);
    let from, to = lines_ahead(f.native_cache, text, opts.revision, language, first, past);
    let ok = native_highlights(f, language, text, from, to, opts, remember);
    ts::impatient();
    if !ts::frame.stopped {
        if waiting { f.plain_since = 0; }
        return ok;
    }
    if !carry && !ok && early_highlights(f, language, text, first, past, opts.revision) {
        if remember {
            cache_highlights(f.native_cache, opts.revision, language, first, past, opts.rainbow_brackets, f.syntax_spans, EARLY_COLORS);
        }
        return true;
    }
    if !carry {
        if !waiting {
            f.plain_view = opts.diagnostic_view;
            f.plain_since = clock_ns();
        }
        // A parse as long as this may still take a while, or fail.
        f.plain_lexed = !ok && lexer_due(f, true);
        if f.plain_lexed { return false; }
    }
    if slot >= 0 && (carry || !ok) {
        f.syntax_spans.pop_n(f.syntax_spans.len-kept);
        carry_colors(f, slot, opts.revision, text.len+opts.unseen);
    }
    true
}

fn native_highlights(f: Frame&, language: i64, text: const u8[:],
                     first: i64, past: i64, opts: const Options&, remember: bool) -> bool {
    if language < 0 { return false; }
    var marks: ts::Mark[>..] = [];
    let colors = if opts.rainbow_brackets { f.theme.rainbow_length } else { 0 };
    if !ts::highlights(language, text, first, past, opts.revision, colors, marks) { return false; }
    add_marks(f, marks);
    if remember && !(ts::frame.patient && ts::frame.stopped) {
        cache_highlights(f.native_cache, opts.revision, language, first, past,
                         opts.rainbow_brackets, f.syntax_spans);
    }
    true
}

// Outer grammar first, then children. Rendering consumes spans by position
// but restores this order when several styles overlap.
fn add_marks(f: Frame&, marks: const ts::Mark[:]) {
    for &m in marks { token_style(f, m.start, m.end, m.name); }
    sort(f.syntax_spans) { a, b => a.start < b.start };
}

fn early_highlights(f: Frame&, language: i64, text: const u8[:], first: i64, past: i64, revision: i64) -> bool {
    var marks: ts::Mark[>..] = [];
    if !ts::early_highlights(language, text, first, past, revision, marks) { return false; }
    add_marks(f, marks);
    true
}

// A checkpoint stores the lexer state just after a complete line.
const LEXICAL_POINTS = 4096;
const LEXICAL_STRIDE = 4096;

fn lexical_count(points: const LexicalCheckpoint[:], at: i64) -> i64 {
    var low = 0;
    var high = points.len;
    while low < high {
        let mid = low + (high-low)/2;
        if points[mid].byte <= at { low = mid+1; }
        else { high = mid; }
    }
    low
}

fn lexical_restore(f: Frame&, size: i64, language: i64, revision: i64,
                   first: i64, pos: i64&, state: LexicalState&) -> i64 {
    if f.lexical_language != language {
        f.lexical_points.clear();
        f.lexical_language = language;
    }
    if f.lexical_revision != revision || f.lexical_size != size {
        let keep = ts::unchanged_prefix(f.lexical_revision, revision, f.lexical_size, size);
        let count = lexical_count(f.lexical_points, keep);
        f.lexical_points.pop_n(f.lexical_points.len-count);
        f.lexical_revision = revision;
        f.lexical_size = size;
    }
    if f.lexical_points.len == 0 {
        f.lexical_stride = LEXICAL_STRIDE;
        return f.lexical_stride;
    }
    let low = lexical_count(f.lexical_points, first);
    if low > 0 && f.lexical_points[low-1].byte > pos {
        pos = f.lexical_points[low-1].byte;
        state = f.lexical_points[low-1].state;
    }
    f.lexical_points[f.lexical_points.len-1].byte+f.lexical_stride
}

// Increase the spacing as the file grows. Keep coverage at both ends
// without copying the document or capping checkpoints at a byte offset.
fn lexical_record(f: Frame&, byte: i64, state: LexicalState) -> i64 {
    if f.lexical_points.len == LEXICAL_POINTS {
        for i in LEXICAL_POINTS/2 { f.lexical_points[i] = f.lexical_points[2*i+1]; }
        f.lexical_points.pop_n(LEXICAL_POINTS/2);
        f.lexical_stride *= 2;
    }
    f.lexical_points.push(LexicalCheckpoint { byte: byte, state: state });
    byte+f.lexical_stride
}

fn ensure_syntax_generation(f: Frame&) {
    if f.syntax_generation != ts::generation {
        clear_cache(f.native_cache);
        f.popup_source.clear();
        f.signature.bytes.clear();
        f.lexical_size = -1;
        f.lexical_points.clear();
        f.lexical_language = AUTO_LANGUAGE;
        f.lexical_revision = -1;
        f.syntax_generation = ts::generation;
    }
}

// Start the lexer with up to 4 KiB of preceding complete lines.
fn lex_nearby(f: Frame&, text: const u8[:], first: i64, past: i64, lex: const Lexer&, show_from: i64) {
    var state = LexicalState {};
    var p = max(0, first-4096);
    if p > 0 { p += hx::line_pos(text[p..first], 1); }
    while p < past && p < text.len {
        let end = hx::line_end(text[..past], p);
        lex_line(f, text, p, end, lex, state, p >= first, show_from);
        p = hx::next_grapheme(text, end);
    }
}

fn highlight_document(f: Frame&, path: const u8[:], text: const u8[:], first: i64,
                      past: i64, cache: LineCache&, opts: const Options&, native: bool = true,
                      display_start: i64 = -1, remember: bool = true, pane: bool = false) {
    if !opts.syntax || first >= past || first >= text.len { return; }
    ensure_syntax_generation(f);
    let lex = lexer(captures::words, path, text, opts.language, opts.rainbow_brackets);
    let show_from = max(first, display_start);
    if remember && cached_highlights(f.native_cache, opts.revision, lex.id, show_from, past,
                         opts.rainbow_brackets, f.syntax_spans) { return; }
    if pane && pane_highlights(f, lex.id, text, show_from, past, opts, remember) { return; }
    if native && !pane && native_highlights(f, lex.id, text, show_from, past, opts, remember) { return; }
    if !has_colors(lex.id) { return; }
    if cache.syntax_start > first || cache.syntax_language != lex.id || cache.syntax_generation != ts::generation {
        cache.syntax_generation = ts::generation;
        cache.syntax_start = 0;
        cache.syntax_language = lex.id;
        cache.syntax_state = LexicalState {};
    }
    var state = cache.syntax_state;
    var p = cache.syntax_start;
    let history = opts.revision >= 0 && first > 16384;
    let size = text.len+opts.unseen;
    var next = size+1;
    if history && p < first { next = lexical_restore(f, size, lex.id, opts.revision, first, p, state); }
    let deadline = if pane && history && ts::interactive { clock_ns()+LEXER_NS } else { -1 };
    var look = p+65536;
    while p < first {
        let end = hx::line_end(text, p);
        lex_line(f, text, p, end, lex, state, false);
        p = hx::next_grapheme(text, end);
        if p >= next { next = lexical_record(f, p, state); }
        if deadline < 0 || p < look || p >= first { continue; }
        look = p+65536;
        if clock_ns() < deadline { continue; }
        // The next frame continues here. Until then guess that the visible
        // lines do not start inside a comment or a string.
        let points .= f.lexical_points;
        if points.len == 0 || points[points.len-1].byte < p { let _ = lexical_record(f, p, state); }
        ts::postpone();
        lex_nearby(f, text, first, past, lex, show_from);
        return;
    }
    cache.syntax_start = first;
    cache.syntax_state = state;
    p = first;
    while p < past && p < text.len {
        let end = hx::line_end(text[..past], p);
        lex_line(f, text, p, end, lex, state, true, show_from);
        p = hx::next_grapheme(text, end);
    }
    if remember && !ts::frame.stopped {
        cache_highlights(f.native_cache, opts.revision, lex.id, show_from, past,
                         opts.rainbow_brackets, f.syntax_spans);
    }
}

// Several minified lines can put megabytes of hidden text between two
// visible rows. Query disjoint windows and cache the assembled result as
// one pane, preserving the four-view cache and avoiding offscreen spans.
fn highlight_rows(f: Frame&, path: const u8[:], text: const u8[:],
                  rows: const VisualLine[:], vp: Viewport&, opts: const Options&) {
    if !opts.syntax || rows.len == 0 { return; }
    let first = rows[0].start;
    let past = min(text.len, rows[rows.len-1].end);
    var gaps = false;
    for i in 1..rows.len {
        if rows[i].start-rows[i-1].end > 2048 { gaps = true; break; }
    }
    if !gaps {
        highlight_document(f, path, text, rows[0].line_start, past, vp.cache, opts, true, first, true, true);
        return;
    }
    ensure_syntax_generation(f);
    let lex = lexer(captures::words, path, text, opts.language, opts.rainbow_brackets);
    let save = f.inlays.len == 0 && !wraps(vp.width, opts) && opts.revision >= 0;
    let left = vp.left/1024*1024;
    if save && cached_highlights(f.native_cache, opts.revision, lex.id, first, past,
                                opts.rainbow_brackets, f.syntax_spans, left, vp.width) { return; }
    var merged: Highlight[>..] = [];
    var from = 0;
    for i in 1..rows.len+1 {
        if i < rows.len && rows[i].start-rows[i-1].end <= 2048 { continue; }
        let start = rows[from].start;
        let end = min(text.len, rows[i-1].end);
        if start < end {
            highlight_document(f, path, text, rows[from].line_start, end, vp.cache, opts, true, start, false, true);
            let order = merged.len;
            for h in f.syntax_spans {
                let a = max(h.start, start);
                let b = min(h.end, end);
                if a < b {
                    merged.push(Highlight { start: a, end: b, style: h.style, order: order+h.order });
                }
            }
            f.syntax_spans.clear();
        }
        from = i;
    }
    f.syntax_spans.append(merged);
    if save && !ts::frame.pending {
        cache_highlights(f.native_cache, opts.revision, lex.id, first, past,
                         opts.rainbow_brackets, merged, left, vp.width);
    }
}

// Large picker previews should cost about as much as the few visible
// lines. Start the lexer with up to 4 KiB of preceding complete lines.
// Exclude any wide, hidden intervals between clipped rows.
fn highlight_preview(f: Frame&, path: const u8[:], text: const u8[:],
                     rows: const VisualLine[:], opts: const Options&) {
    if !opts.syntax || rows.len == 0 { return; }
    let lex = lexer(captures::words, path, text, opts.language, opts.rainbow_brackets);
    if !has_colors(lex.id) { return; }
    var state = LexicalState {};
    let start = rows[0].line_start;
    var p = max(0, start-4096);
    if p > 0 { p += hx::line_pos(text[p..start], 1); }
    while p < start {
        let end = hx::line_end(text, p);
        lex_line(f, text, p, end, lex, state, false);
        p = hx::next_grapheme(text, end, true);
    }
    var line = -1;
    for row in rows {
        if row.line == line { continue; }
        line = row.line;
        lex_line(f, text, row.line_start, row.line_end, lex, state, true, row.start);
    }
}
