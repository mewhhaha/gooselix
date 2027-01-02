// The C preprocessor. An expansion is a context on a stack above the
// innermost file. A macro stays disabled until its context has been read,
// and its name in that text is frozen for good.
namespace cc;
import std;
import os;
import stdx.path;
import tree_sitter.cc.unit;
import tree_sitter.cc.tokens;
import tree_sitter.cc.headers;

const MAX_INCLUDES = 64;        // at a time
const MAX_FILES = 4096;         // in all, because files can include each other twice
const MAX_PARAMETERS = 64;
const MAX_EXPANSION = 1 << 22;
const MAX_NESTING = 256;        // of brackets, as in clang

// ---- files ---------------------------------------------------------------

fn open_file(u: Unit&, name: const u8[:], text: const u8[:]) {
    if u.open_files.len >= MAX_INCLUDES { fail_at(u, Token {}, "includes are nested too deeply"); }
    if u.files.len >= MAX_FILES { fail_at(u, Token {}, "too many includes"); }
    let at = load_text(u, text);
    // The text ends in a line break and three zeros, for lookahead.
    let past = u.text.len-3;
    let name_at = u.text.len;
    u.text.append(name);
    u.open_files.push(u.files.len);
    u.files.push(File { name_at: name_at, name_len: name.len, at: at, past: past, .. });
}

fn read_once(u: const Unit&, name: const u8[:]) -> bool {
    for &entry in u.files {
        if entry.once && u.text[entry.name_at..entry.name_at+entry.name_len] == name { return true; }
    }
    false
}

// The headers that Tree-sitter generates next to each scanner do not count.
fn add_to_digest(u: Unit&, file: const u8[:], text: const u8[:]) {
    if path::basename(path::parent(file)) != "tree_sitter" { u.digest = hash_combine(u.digest, hash(text)); }
}

fn include_path(u: Unit&, spelled: const u8[:]) -> bool {
    // One spelling per file, for `#pragma once` and the check of the root.
    var file: u8[>..] = [];
    if !path::canonicalize(spelled, file) { return false; }
    if u.source_root.len > 0 && !path::in_tree(file, u.source_root) { return false; }
    if read_once(u, file) { return true; }
    var text: u8[>..] = [];
    if !path::regular(file) || !path::load(file, text) { return false; }
    add_to_digest(u, file, text);
    open_file(u, file, text);
    true
}

fn include(u: Unit&, file: File&, token: Token) {
    let _ = skip_blanks(u, file);
    let open = u.text[file.at];
    let close = if open == '<' { '>' } else { '"' };
    if open != '<' && open != '"' { fail_at(u, token, "unsupported #include"); }
    let first = file.at+1;
    var past = first;
    while u.text[past] != close {
        if u.text[past] == '\n' { fail_at(u, token, "unterminated #include"); }
        past += 1;
    }
    let name = u.text[first..past];
    file.at = past+1;
    var candidate: u8[>..] = [];
    if open == '"' {
        path::join(path::parent(u.text[file.name_at..file.name_at+file.name_len]), name, candidate);
        if include_path(u, candidate) { return; }
        candidate.clear();
    }
    path::join(u.include_dir, name, candidate);
    if include_path(u, candidate) { return; }
    if u.cplusplus { include_cplusplus(u, name, token); } else { include_system(u, name, token); }
}

// C++ has one text for all headers of its own, and <cname> for <name.h>.
fn include_cplusplus(u: Unit&, name: const u8[:], token: Token) {
    if is_cplusplus_header(name) {
        if !read_once(u, "c++") { open_file(u, "c++", CPLUSPLUS); }
        return;
    }
    if name.len < 2 || name[0] != 'c' || find(name, ".") >= 0 { include_system(u, name, token); return; }
    var plain: u8[>..] = [];
    format(plain, name[1..], ".h");
    include_system(u, plain, token);
}

fn include_system(u: Unit&, name: const u8[:], token: Token) {
    if read_once(u, name) { return; }
    let header, known = system_header(name);
    if !known {
        var what: u8[>..] = [];
        format(what, "cannot find header ", name);
        fail_at(u, token, what);
    }
    open_file(u, name, header);
}

// ---- directives ----------------------------------------------------------

// Copies the rest of a directive's line to `pool`.
fn read_line(u: Unit&, file: File&, index: i64) -> Span {
    let first = u.pool.len;
    loop {
        let saved = file;
        let token = read_token(u, file, index);
        if token.kind == TokenKind.End || token.flags & STARTS_LINE != 0 { file = saved; break; }
        u.pool.push(token);
    }
    Span { first: first, past: u.pool.len }
}

// #error with its text.
fn fail_directive(u: Unit&, hash: Token, line: Span) {
    var what: u8[>..] = [];
    what.append("#error");
    for token in u.pool[line.first..line.past] { what.push(' '); what.append(spelling(u, token)); }
    fail_at(u, Token { line: hash.line, file: hash.file, .. }, what);
}

fn directive(u: Unit&, hash: Token) {
    let index = u.open_files[u.open_files.len-1];
    let file .= u.files[index];
    let saved = file;
    let name = read_token(u, file, index);
    if name.kind == TokenKind.End || name.flags & STARTS_LINE != 0 { file = saved; return; }
    if name.kind != TokenKind.Name { fail_at(u, name, "unknown directive"); }
    if name.word == KW_INCLUDE { include(u, file, name); return; }
    let line = read_line(u, file, index);
    match name.word {
        KW_DEFINE => { define_macro(u, line, name); },
        KW_UNDEF => { u.macro_of[macro_name(u, line, name).word] = -1; },
        KW_IF => { branch(u, evaluate_line(u, line, name)); },
        KW_IFDEF, KW_IFNDEF => { branch(u, is_defined(u, macro_name(u, line, name).word) == (name.word == KW_IFDEF)); },
        KW_ELIF, KW_ELSE => {
            // Reached at the end of a branch that was taken.
            if u.conditions.len == 0 { fail_at(u, name, "unexpected conditional"); }
            skip_branch(u);
        },
        KW_ENDIF => {
            if u.conditions.len == 0 { fail_at(u, name, "unexpected conditional"); }
            let _ = u.conditions.pop();
        },
        KW_ERROR => { fail_directive(u, hash, line); },
        KW_PRAGMA => { if line.first < line.past && is_name(u.pool[line.first], KW_ONCE) { file.once = true; } },
        KW_LINE_1, KW_WARNING, KW_IDENT => {},
        _ => { fail_at(u, name, "unknown directive"); },
    }
}

// The name that a directive starts with.
fn macro_name(u: Unit&, line: Span, directive: Token) -> Token {
    if line.first == line.past || u.pool[line.first].kind != TokenKind.Name { fail_at(u, directive, "expected a macro name"); }
    u.pool[line.first]
}

fn is_defined(u: const Unit&, word: i64) -> bool {
    u.macro_of[word] >= 0 || word == KW_LINE || word == KW_FILE || word == KW_COUNTER ||
        word == KW_HAS_INCLUDE || word == KW_HAS_ATTRIBUTE || word == KW_HAS_BUILTIN || word == KW_HAS_FEATURE ||
        (word == KW_CPLUSPLUS && u.cplusplus)
}

fn branch(u: Unit&, taken: bool) {
    u.conditions.push(taken);
    if !taken { skip_branch(u); }
}

// Skips to the next branch to read, or past the end of the conditional.
fn skip_branch(u: Unit&) {
    let index = u.open_files[u.open_files.len-1];
    let file .= u.files[index];
    var depth = 0;
    loop {
        let hash = read_token(u, file, index);
        if hash.kind == TokenKind.End { fail_at(u, hash, "unterminated conditional"); }
        if hash.flags & STARTS_LINE == 0 || !is_punctuator(hash, '#') { continue; }
        let saved = file;
        let name = read_token(u, file, index);
        if name.flags & STARTS_LINE != 0 { file = saved; continue; }
        if name.kind != TokenKind.Name { continue; }
        match name.word {
            KW_IF, KW_IFDEF, KW_IFNDEF => { depth += 1; },
            KW_ENDIF => {
                if depth == 0 { let _ = u.conditions.pop(); return; }
                depth -= 1;
            },
            KW_ELSE, KW_ELIF => {
                if depth > 0 { continue; }
                let line = read_line(u, file, index);
                if u.conditions[u.conditions.len-1] || (name.word == KW_ELIF && !evaluate_line(u, line, name)) { continue; }
                u.conditions[u.conditions.len-1] = true;
                return;
            },
            _ => {},
        }
    }
}

fn define_macro(u: Unit&, line: Span, at: Token) {
    let name = macro_name(u, line, at);
    var entry = Macro { word: name.word, first: line.first+1, past: line.past, .. };
    if entry.first < line.past && is_punctuator(u.pool[entry.first], '(') && u.pool[entry.first].flags & AFTER_SPACE == 0 {
        entry.first_parameter = u.parameter_words.len;
        entry.parameters = 0;
        var i = entry.first+1;
        loop {
            if i >= line.past { fail_at(u, name, "unterminated macro parameters"); }
            let token = u.pool[i];
            i += 1;
            if is_punctuator(token, ')') { break; }
            if is_punctuator(token, ',') { continue; }
            if is_punctuator(token, ELLIPSIS) {
                entry.variadic = true;
                // `args...` names the parameter itself.
                if i-2 > entry.first && u.pool[i-2].kind == TokenKind.Name { continue; }
                u.parameter_words.push(KW_VA_ARGS);
            } else if token.kind == TokenKind.Name { u.parameter_words.push(token.word); }
            else { fail_at(u, token, "bad macro parameter"); }
            entry.parameters += 1;
        }
        if entry.parameters > MAX_PARAMETERS { fail_at(u, name, "too many macro parameters"); }
        entry.first = i;
    }
    u.macro_of[name.word] = u.macros.len;
    u.macros.push(entry);
}

// Defines an object-like macro from source text.
fn predefine(u: Unit&, name: const u8[:], body: const u8[:]) {
    let word = intern_name(u, name);
    let at = load_text(u, body);
    var file = File { name_at: at, name_len: 0, at: at, past: u.text.len-3, .. };
    let first = u.pool.len;
    loop {
        let token = read_token(u, file, 0);
        if token.kind == TokenKind.End { break; }
        u.pool.push(token);
    }
    u.macro_of[word] = u.macros.len;
    u.macros.push(Macro { word: word, first: first, past: u.pool.len, .. });
}

// ---- expansion -----------------------------------------------------------

fn pop_context(u: Unit&) {
    let context = u.contexts.pop();
    if context.macro >= 0 { u.macros[context.macro].busy -= 1; }
}

recursive fn next_raw(u: Unit&) -> Token {
    loop {
        if u.contexts.len > 0 {
            let top .= u.contexts[u.contexts.len-1];
            if top.at < top.past { top.at += 1; return u.pool[top.at-1]; }
            if top.barrier { return Token {}; }
            pop_context(u);
            continue;
        }
        let index = u.open_files[u.open_files.len-1];
        let token = read_token(u, u.files[index], index);
        if token.kind == TokenKind.End {
            if u.open_files.len == 1 {
                if u.conditions.len > 0 { fail_at(u, token, "unterminated conditional"); }
                return token;
            }
            let _ = u.open_files.pop();
            continue;
        }
        if token.flags & STARTS_LINE != 0 && is_punctuator(token, '#') { directive(u, token); continue; }
        return token;
    }
}

recursive fn next_expanded(u: Unit&) -> Token {
    loop {
        var token = next_raw(u);
        if token.kind != TokenKind.Name || token.flags & FROZEN != 0 { return token; }
        if token.word == KW_LINE || token.word == KW_COUNTER || token.word == KW_FILE { return builtin_macro(u, token); }
        let index = u.macro_of[token.word];
        if index < 0 { return token; }
        if u.macros[index].busy > 0 { token.flags |= FROZEN; return token; }
        if !expand_macro(u, token, index) { return token; }
    }
}

fn builtin_macro(u: Unit&, token: Token) -> Token {
    var result = token;
    let at = u.text.len;
    if token.word == KW_FILE {
        let file .= u.files[token.file];
        result.kind = TokenKind.Text;
        // Without the directories, so that the code is the same wherever
        // the sources are.
        let name = u.text[file.name_at..file.name_at+file.name_len];
        format(u.text, "\"", name[rfind(name, "/")+1..], "\"");
    } else {
        result.kind = TokenKind.Number;
        var number: i64 = token.line;
        if token.word == KW_COUNTER { number = u.counter; u.counter += 1; }
        format(u.text, number);
    }
    result.at = at;
    result.len = u.text.len-at;
    result
}

fn push_tokens(u: Unit&, span: Span, macro: i64, barrier: bool) {
    if macro >= 0 { u.macros[macro].busy += 1; }
    u.contexts.push(Context { at: span.first, past: span.past, macro: macro, barrier: barrier });
}

// Moves a finished result from the `expanded` stack to `pool`.
fn settle(u: Unit&, mark: i64) -> Span {
    let first = u.pool.len;
    if first > MAX_EXPANSION { fail_at(u, Token {}, "macro expansion is too large"); }
    u.pool.append(u.expanded[mark..]);
    u.expanded.resize(mark, Token {});
    Span { first: first, past: u.pool.len }
}

// False if a function-like macro has no argument list.
recursive fn expand_macro(u: Unit&, name: Token, index: i64) -> bool {
    let entry = u.macros[index];
    if entry.parameters < 0 {
        let mark = u.expanded.len;
        substitute(u, entry, name, [Span {}][..0], [Span {}][..0]);
        push_tokens(u, settle(u, mark), index, false);
        return true;
    }
    let open = next_raw(u);
    if !is_punctuator(open, '(') {
        if open.kind != TokenKind.End {
            u.pool.push(open);
            push_tokens(u, Span { first: u.pool.len-1, past: u.pool.len }, -1, false);
        }
        return false;
    }
    var raw: Span[..64] = [];
    collect_arguments(u, entry, name, raw);
    // Arguments are expanded on their own before they are inserted.
    var full: Span[..64] = [];
    for span in raw {
        push_tokens(u, span, -1, true);
        let mark = u.expanded.len;
        loop {
            let token = next_expanded(u);
            if token.kind == TokenKind.End { break; }
            u.expanded.push(token);
        }
        pop_context(u);
        full.push(settle(u, mark));
    }
    let mark = u.expanded.len;
    substitute(u, entry, name, raw[..], full[..]);
    push_tokens(u, settle(u, mark), index, false);
    true
}

recursive fn collect_arguments(u: Unit&, entry: Macro, name: Token, raw: Span[..64]&) {
    let mark = u.expanded.len;
    var depth = 0;
    loop {
        var token = next_raw(u);
        if token.kind == TokenKind.End { fail_at(u, name, "unterminated macro arguments"); }
        let rest = entry.variadic && raw.len == entry.parameters-1;
        if depth == 0 && (is_punctuator(token, ')') || (is_punctuator(token, ',') && !rest)) {
            if raw.len == MAX_PARAMETERS { fail_at(u, name, "too many macro arguments"); }
            raw.push(settle(u, mark));
            if token.word == ')' { break; }
            continue;
        }
        if token.kind == TokenKind.Punctuator {
            if token.word == '(' { depth += 1; }
            if token.word == ')' { depth -= 1; }
        }
        if token.kind == TokenKind.Name && u.macro_of[token.word] >= 0 && u.macros[u.macro_of[token.word]].busy > 0 {
            token.flags |= FROZEN;
        }
        u.expanded.push(token);
    }
    if entry.parameters == 0 && raw.len == 1 && raw[0].first == raw[0].past { raw.pop_n(1); }
    // Variable arguments may be missing altogether.
    if entry.variadic && raw.len == entry.parameters-1 { raw.push(Span {}); }
    if raw.len != entry.parameters { fail_at(u, name, "wrong number of macro arguments"); }
}

fn parameter_index(u: const Unit&, entry: Macro, token: Token) -> i64 {
    if token.kind != TokenKind.Name { return -1; }
    for i in entry.parameters { if u.parameter_words[entry.first_parameter+i] == token.word { return i; } }
    -1
}

// Appends the expansion to `expanded`.
fn substitute(u: Unit&, entry: Macro, name: Token, raw: const Span[:], full: const Span[:]) {
    let mark = u.expanded.len;
    var i = entry.first;
    var paste = false;
    while i < entry.past {
        let token = u.pool[i];
        i += 1;
        if is_punctuator(token, PASTE) && u.expanded.len > mark { paste = true; continue; }
        if entry.parameters >= 0 && is_punctuator(token, '#') && i < entry.past && parameter_index(u, entry, u.pool[i]) >= 0 {
            let span = raw[parameter_index(u, entry, u.pool[i])];
            i += 1;
            insert(u, stringify(u, span, token), paste);
            paste = false;
            continue;
        }
        let parameter = parameter_index(u, entry, token);
        if parameter < 0 { insert(u, token, paste); paste = false; continue; }
        let pasted_next = i < entry.past && is_punctuator(u.pool[i], PASTE);
        let span = if paste || pasted_next { raw[parameter] } else { full[parameter] };
        // GNU C drops the comma of `, ## __VA_ARGS__` along with an empty
        // list and pastes nothing otherwise.
        if paste && entry.variadic && parameter == entry.parameters-1 && is_punctuator(u.expanded[u.expanded.len-1], ',') {
            paste = false;
            if span.first == span.past { let _ = u.expanded.pop(); continue; }
        }
        if span.first == span.past {
            if paste || pasted_next { insert(u, Token { kind: TokenKind.Placemarker, .. }, paste); }
            paste = false;
            continue;
        }
        for k in span.first..span.past {
            var copy = u.pool[k];
            if k == span.first { copy.flags = (copy.flags & ~AFTER_SPACE) | (token.flags & AFTER_SPACE); }
            insert(u, copy, paste && k == span.first);
        }
        paste = false;
    }
    // Errors point at the use of the macro.
    var kept = mark;
    for k in mark..u.expanded.len {
        var token = u.expanded[k];
        if token.kind == TokenKind.Placemarker { continue; }
        token.flags &= ~STARTS_LINE;
        if kept == mark { token.flags = (token.flags & ~AFTER_SPACE) | (name.flags & AFTER_SPACE); }
        token.line = name.line;
        token.file = name.file;
        u.expanded[kept] = token;
        kept += 1;
    }
    u.expanded.resize(kept, Token {});
}

fn insert(u: Unit&, token: Token, paste: bool) {
    if u.expanded.len > MAX_EXPANSION { fail_at(u, token, "macro expansion is too large"); }
    if !paste { u.expanded.push(token); return; }
    let left = u.expanded.pop();
    if left.kind == TokenKind.Placemarker { u.expanded.push(token); return; }
    if token.kind == TokenKind.Placemarker { u.expanded.push(left); return; }
    let at = u.text.len;
    make_room(u, left.len+token.len);
    u.text.append(spelling(u, left));
    u.text.append(spelling(u, token));
    let past = u.text.len;
    u.text.append("\n\0\0\0");
    var file = File { name_at: 0, name_len: 0, at: at, past: past, starts_line: false, .. };
    var joined = read_token(u, file, left.file);
    if file.at != past { fail_at(u, left, "invalid token paste"); }
    joined.flags = left.flags;
    joined.line = left.line;
    u.expanded.push(joined);
}

fn stringify(u: Unit&, span: Span, hash: Token) -> Token {
    let at = u.text.len;
    u.text.push('"');
    for i in span.first..span.past {
        let token = u.pool[i];
        if i > span.first && token.flags & AFTER_SPACE != 0 { u.text.push(' '); }
        let quoted = token.kind == TokenKind.Text || token.kind == TokenKind.Character;
        make_room(u, token.len);
        for ch in spelling(u, token) {
            if quoted && (ch == '"' || ch == '\\') { u.text.push('\\'); }
            u.text.push(ch);
        }
    }
    u.text.push('"');
    Token { kind: TokenKind.Text, flags: hash.flags, at: at, len: u.text.len-at, .. }
}

// ---- conditions ----------------------------------------------------------

fn number_token(u: Unit&, like: Token, value: bool) -> Token {
    let at = u.text.len;
    u.text.push(if value { '1' } else { '0' });
    Token { kind: TokenKind.Number, file: like.file, at: at, len: 1, line: like.line, .. }
}

// Resolves `defined` and the __has_ operators, which must see the names
// themselves, then expands and evaluates the line.
fn evaluate_line(u: Unit&, line: Span, at: Token) -> bool {
    let mark = u.expanded.len;
    var i = line.first;
    while i < line.past {
        let token = u.pool[i];
        i += 1;
        if token.kind != TokenKind.Name || (token.word != KW_DEFINED && token.word != KW_HAS_INCLUDE &&
           token.word != KW_HAS_ATTRIBUTE && token.word != KW_HAS_BUILTIN && token.word != KW_HAS_FEATURE) {
            u.expanded.push(token);
            continue;
        }
        let open = i < line.past && is_punctuator(u.pool[i], '(');
        if open { i += 1; }
        if i >= line.past { fail_at(u, token, "expected a name"); }
        let known = token.word == KW_DEFINED && u.pool[i].kind == TokenKind.Name && is_defined(u, u.pool[i].word);
        i += 1;
        while open && i < line.past && !is_punctuator(u.pool[i-1], ')') { i += 1; }
        u.expanded.push(number_token(u, token, known));
    }
    push_tokens(u, settle(u, mark), -1, true);
    loop {
        let token = next_expanded(u);
        if token.kind == TokenKind.End { break; }
        u.expanded.push(token);
    }
    pop_context(u);
    let span = settle(u, mark);
    if span.first == span.past { fail_at(u, at, "#if without an expression"); }
    var position = span.first;
    let value = condition_value(u, position, span.past, 0);
    if position != span.past { fail_at(u, u.pool[position], "unexpected token in a condition"); }
    value != 0
}

// Binding strength of a binary operator, zero for anything else.
fn precedence(token: Token) -> i64 {
    if token.kind != TokenKind.Punctuator { return 0; }
    match token.word {
        '?' => 1, OR_OR => 2, AND_AND => 3, '|' => 4, '^' => 5, '&' => 6, EQUAL, NOT_EQUAL => 7,
        '<', '>', LESS_EQUAL, GREATER_EQUAL => 8, SHIFT_LEFT, SHIFT_RIGHT => 9, '+', '-' => 10,
        '*', '/', '%' => 11, _ => 0,
    }
}

fn apply(u: Unit&, token: Token, a: i64, b: i64) -> i64 {
    match token.word {
        OR_OR => if a != 0 || b != 0 { 1 } else { 0 },
        AND_AND => if a != 0 && b != 0 { 1 } else { 0 },
        '|' => a|b, '^' => a^b, '&' => a&b,
        EQUAL => if a == b { 1 } else { 0 }, NOT_EQUAL => if a != b { 1 } else { 0 },
        '<' => if a < b { 1 } else { 0 }, '>' => if a > b { 1 } else { 0 },
        LESS_EQUAL => if a <= b { 1 } else { 0 }, GREATER_EQUAL => if a >= b { 1 } else { 0 },
        SHIFT_LEFT => a << (b & 63), SHIFT_RIGHT => a >> (b & 63),
        '+' => a+b, '-' => a-b, '*' => a*b,
        _ => {
            if b == 0 { fail_at(u, token, "division by zero in a condition"); }
            if b == -1 { return if token.word == '/' { 0-a } else { 0 }; }
            if token.word == '/' { a/b } else { rem(a, b) }
        },
    }
}

recursive fn condition_value(u: Unit&, at: i64&, past: i64, least: i64) -> i64 {
    var left = condition_operand(u, at, past);
    while at < past {
        let token = u.pool[at];
        let strength = precedence(token);
        if strength == 0 || strength <= least { break; }
        at += 1;
        if strength == 1 {
            let yes = condition_value(u, at, past, 0);
            if at >= past || !is_punctuator(u.pool[at], ':') { fail_at(u, token, "expected `:`"); }
            at += 1;
            let no = condition_value(u, at, past, 0);
            left = if left != 0 { yes } else { no };
        } else { left = apply(u, token, left, condition_value(u, at, past, strength)); }
    }
    left
}

recursive fn condition_operand(u: Unit&, at: i64&, past: i64) -> i64 {
    if at >= past { fail_at(u, u.pool[past-1], "incomplete condition"); }
    let token = u.pool[at];
    at += 1;
    if token.kind == TokenKind.Name { return if token.word == KW_TRUE && u.cplusplus { 1 } else { 0 }; }
    if token.kind == TokenKind.Character { return character_value(u, token); }
    if token.kind == TokenKind.Number { return integer_text(spelling(u, token)); }
    if token.kind == TokenKind.Punctuator {
        match token.word {
            '!' => { return if condition_operand(u, at, past) == 0 { 1 } else { 0 }; },
            '~' => { return ~condition_operand(u, at, past); },
            '-' => { return -condition_operand(u, at, past); },
            '+' => { return condition_operand(u, at, past); },
            '(' => {
                let value = condition_value(u, at, past, 0);
                if at >= past || !is_punctuator(u.pool[at], ')') { fail_at(u, token, "expected `)`"); }
                at += 1;
                return value;
            },
            _ => {},
        }
    }
    fail_at(u, token, "unexpected token in a condition");
    0
}

// Digits without regard to a suffix.
fn integer_text(text: const u8[:]) -> i64 {
    var base = 10;
    var at = 0;
    if text.len > 1 && text[0] == '0' {
        let kind = text[1]|32;
        base = if kind == 'x' { 16 } else if kind == 'b' { 2 } else { 8 };
        at = if base == 8 { 1 } else { 2 };
    }
    var value = 0;
    while at < text.len {
        let digit = ascii::hex_value(text[at]);
        if text[at] != '\'' {
            if digit < 0 || digit >= base { break; }
            value = value*base+digit;
        }
        at += 1;
    }
    value
}

// ---- whole unit ----------------------------------------------------------

fn preprocess(u: Unit&, file: const u8[:]) {
    var text: u8[>..] = [];
    if !path::regular(path::metadata(file)) || !path::load(file, text) { fail_at(u, Token {}, "cannot read the scanner"); }
    add_to_digest(u, "", text);
    predefine(u, "__STDC__", "1");
    predefine(u, "__STDC_VERSION__", "201112L");
    predefine(u, "__STDC_HOSTED__", "1");
    predefine(u, "__GNUC__", "4");
    predefine(u, "__GNUC_MINOR__", "2");
    predefine(u, "__GNUC_PATCHLEVEL__", "1");
    predefine(u, "__linux__", "1");
    predefine(u, "__unix__", "1");
    predefine(u, "__LP64__", "1");
    predefine(u, "__x86_64__", "1");
    predefine(u, "__CHAR_BIT__", "8");
    if u.cplusplus { predefine(u, "__cplusplus", "201402L"); }
    open_file(u, file, text);
    var depth = 0;
    loop {
        let token = next_expanded(u);
        if token.kind == TokenKind.Punctuator {
            match token.word { '(', '[', '{' => { depth += 1; }, ')', ']', '}' => { depth -= 1; }, _ => {}, }
            if depth > MAX_NESTING { fail_at(u, token, "brackets are nested too deeply"); }
        }
        if u.tokens.len > MAX_EXPANSION { fail_at(u, token, "the scanner is too large"); }
        u.tokens.push(token);
        if token.kind == TokenKind.End { break; }
    }
}
