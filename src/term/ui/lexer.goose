// Highlighting for the viewport when no parser is installed. Literals and
// builtin names come from Helix's language queries. The lexer carries block
// comments, string delimiters and bracket depth across visual boundaries.
namespace tui;
import std;
import stdx.named;
import core.chars;
import core.syntax.recognized;
import core.syntax;
import tui.queries;
import tui.buffer;
import term.ui.formatter;

// The languages with rules of their own. Data has keys in front of `:` and `=`.
enum Dialect { Other, Goose, Rust, C, Swift, Haskell, Bash, Python, Julia, Sql, Data, Toml, Html, Markdown, Diff }

let DIALECTS: Named<Dialect>[26] = [
    Named { "", Dialect.Other }, Named { "goose", Dialect.Goose }, Named { "rust", Dialect.Rust }, Named { "c", Dialect.C },
    Named { "swift", Dialect.Swift }, Named { "haskell", Dialect.Haskell }, Named { "bash", Dialect.Bash },
    Named { "python", Dialect.Python }, Named { "julia", Dialect.Julia }, Named { "sql", Dialect.Sql },
    Named { "json", Dialect.Data }, Named { "jsonc", Dialect.Data }, Named { "yaml", Dialect.Data },
    Named { "css", Dialect.Data }, Named { "scss", Dialect.Data }, Named { "ini", Dialect.Data },
    Named { "toml", Dialect.Toml }, Named { "html", Dialect.Html }, Named { "xml", Dialect.Html },
    Named { "vue", Dialect.Html }, Named { "svelte", Dialect.Html }, Named { "markdown", Dialect.Markdown },
    Named { "markdown-rustdoc", Dialect.Markdown }, Named { "quarto", Dialect.Markdown },
    Named { "diff", Dialect.Diff }, Named { "git-rebase", Dialect.Diff },
];

// Words with a scope in every language, and what follows others.
let WORD_SCOPES: Named<const u8[:]>[7] = [
    Named { "", "" }, Named { "true", "constant.builtin.boolean" }, Named { "false", "constant.builtin.boolean" },
    Named { "null", "constant.builtin" }, Named { "nil", "constant.builtin" },
    Named { "self", "variable.builtin" }, Named { "this", "variable.builtin" },
];
let NEXT_SCOPES: Named<const u8[:]>[12] = [
    Named { "", "" }, Named { "class", "type.definition" }, Named { "struct", "type.definition" },
    Named { "type", "type.definition" }, Named { "enum", "type.definition" }, Named { "trait", "type.definition" },
    Named { "interface", "type.definition" }, Named { "import", "namespace" }, Named { "use", "namespace" },
    Named { "namespace", "namespace" }, Named { "package", "namespace" }, Named { "mod", "namespace" },
];

struct Lexer {
    id: i64,
    dialect: Dialect,
    query: i64,
    comment: const u8[:] = "",
    open: const u8[:] = "",
    close: const u8[:] = "",
    rainbow: bool,
}

fn lexer(path: const u8[:], text: const u8[:], selected: i64, rainbow: bool) -> Lexer {
    let id = if selected == AUTO_LANGUAGE { syntax::detect(path, text) } else { selected };
    let profile = syntax::language_name(id);
    if id == GOOSE_LANGUAGE || (id < 0 && ends_with(path, ".goose")) || profile == "goose" {
        return Lexer { id: if id < 0 { GOOSE_LANGUAGE } else { id }, dialect: Dialect.Goose,
                       query: captures::compile(captures::words, "goose"), comment: "//", open: "/*", close: "*/", rainbow: rainbow };
    }
    let dialect, _ = DIALECTS.named(profile);
    var lex = Lexer { id: id, dialect: dialect, query: captures::compile(captures::words, profile), rainbow: rainbow, .. };
    if id >= 0 {
        let language = syntax::language(id);
        lex.comment = language.comment;
        lex.open = language.block_start;
        lex.close = language.block_end;
    }
    if dialect == Dialect.Html { lex.open = "<!--"; lex.close = "-->"; }
    lex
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

fn word_scope(lex: const Lexer&, state: LexicalState, word: const u8[:], before: const u8[:], next: i64,
              prev: i64) -> const u8[:] {
    if lex.dialect == Dialect.Html {
        return if !state.in_tag { "" } else if prev == '<' || prev == '/' { "tag" } else { "attribute" };
    }
    if has_keys(lex.dialect) && (next == '=' || next == ':') { return "variable.other.member"; }
    let literal = captures::scope(captures::words, lex.query, word);
    if literal.len != 0 { return literal; }
    if lex.dialect == Dialect.Sql {
        var lower: u8[..80] = "";
        if word.len <= lower.cap {
            lower.append(word);
            to_lower(lower);
            let name = captures::scope(captures::words, lex.query, lower);
            if name.len != 0 { return name; }
        }
    }
    let known, is_known = WORD_SCOPES.named(word);
    if is_known { return known; }
    let expected, _ = NEXT_SCOPES.named(before);
    if expected.len > 0 { return expected; }
    if prev == '@' { return "attribute"; }
    if next == '!' && lex.dialect == Dialect.Rust { return "function.macro"; }
    if next == '(' || position(["fn", "def", "func", "function"], before) >= 0 {
        return if prev == '.' { "function.method" } else { "function" };
    }
    if prev == '.' { return "variable.other.member"; }
    if word.len > 1 && ascii_upper(word) { return "constant"; }
    if word[0] >= 'A' && word[0] <= 'Z' { return "type"; }
    if lex.dialect != Dialect.Rust && lex.dialect != Dialect.Goose { return "variable"; }
    let is_number = (word[0] == 'i' || word[0] == 'f' || word[0] == 'u') && word.len > 1 && ascii::is_digit(word[1]);
    if is_number || position(["bool", "char", "str", "usize", "isize"], word) >= 0 { "type.builtin" } else { "variable" }
}

fn has_keys(dialect: Dialect) -> bool { dialect == Dialect.Data || dialect == Dialect.Toml }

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
    let nested = lex.open.len > 0 && (match lex.dialect { Rust, Swift, Haskell => true, _ => false });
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
    let ends_with_line = match lex.dialect { Rust, Bash => false, _ => !state.triple && quote != 96 };
    if ends_with_line { state.quote = 0; }
    if visible && p > show_from {
        let next = next_nonspace(text, p, end);
        if has_keys(lex.dialect) && next < end && (text[next] == ':' || text[next] == '=') {
            token_style(f, part, p, "variable.other.member");
        } else {
            let is_character = quote == '\'' && (match lex.dialect { Rust, Goose, C => true, _ => false });
            token_style(f, part, p, if is_character { "constant.character" } else { "string" });
        }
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
    if lex.dialect == Dialect.Markdown { markdown_line(f, text, start, end, state, visible); return; }
    if start >= end { return; }
    if lex.dialect == Dialect.Diff {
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
        if c == '\'' && lex.dialect == Dialect.Rust && p + 1 < end && plain_word(text[p+1]) &&
           (p + 2 >= end || text[p+2] != '\'') {
            p = identifier_end(text, p + 1, end);
            if visible && p > show_from { token_style(f, token, p, "label"); }
            continue;
        }
        if (c == '"' || c == '\'' || c == 96) && (lex.dialect != Dialect.Html || state.in_tag) {
            state.quote = c;
            state.triple = p + 2 < end && text[p + 1] == c && text[p + 2] == c &&
                (match lex.dialect { Python, Toml, Julia => true, _ => false });
            p += if state.triple { 3 } else { 1 };
            quoted_string(f, text, token, p, end, lex, state, visible, show_from);
            before_end = before_start;
            continue;
        }
        if lex.dialect == Dialect.Html {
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
                let scope = word_scope(lex, state, word, text[before_start..before_end], next, prev);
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
