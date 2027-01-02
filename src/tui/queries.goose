// Literal-token fallback for documents without a loaded Tree-sitter grammar.
// Extract anonymous literals, named keywords and exact predicates from the
// bundled highlights.scm files. Structural predicates require a syntax tree
// and are intentionally not treated as global token rules.
namespace captures;
import std;
import core.syntax.query;

struct Rule {
    language: i64,
    word: u8[..80] = "",
    scope: u8[..64] = "",
    rank: i64,
    next: i64,
}

struct Language { name: u8[..255] = "", known: bool = false }

root struct Index {
    languages: Language[>..] = [],
    buckets: i32[4096] = [0; 4096],
    rules: Rule[>..] = [],
}

// What the editor has collected so far.
var words = Index {};

fn bucket(language: i64, word: const u8[:]) -> i64 {
    var h = language;
    for b in word { h = (h * 31 + b) & 4095; }
    h
}

fn lookup(index: const Index&, language: i64, word: const u8[:]) -> i64 {
    if language < 0 || word.len == 0 || word.len > 80 { return -1; }
    var id: i64 = index.buckets[bucket(language, word)];
    while id > 0 {
        let item .= index.rules[id - 1];
        if item.language == language && item.word == word { return id - 1; }
        id = item.next;
    }
    -1
}

fn scope(index: const Index&, language: i64, word: const u8[:]) -> const u8[:] {
    let i = lookup(index, language, word);
    if i < 0 { return ""; }
    index.rules[i].scope
}

fn add(index: Index&, language: i64, word: const u8[:], name: const u8[:], rank: i64) {
    if word.len == 0 || word.len > 80 || name.len == 0 || name.len > 64 || name[0] == '_' { return; }
    for b in word { if b <= 32 { return; } }
    let old = lookup(index, language, word);
    if old >= 0 {
        if index.rules[old].rank <= rank {
            index.rules[old].rank = rank;
            index.rules[old].scope.clear();
            index.rules[old].scope.append(name);
        }
        return;
    }
    let key = bucket(language, word);
    var entry = Rule { language: language, rank: rank, next: index.buckets[key], .. };
    entry.word.append(word);
    entry.scope.append(name);
    index.rules.push(entry);
    index.buckets[key] = index.rules.len as i32;
}

struct Token {
    start: i64,
    end: i64,
    kind: u8,
    parent: i64,
}

fn tokenize(source: const u8[:], tokens: Token[>..]&) {
    var parent = -1;
    var pos = 0;
    while pos < source.len {
        let c = source[pos];
        if c <= 32 { pos += 1; continue; }
        if c == ';' { while pos < source.len && source[pos] != '\n' { pos += 1; } continue; }
        var start = pos;
        pos += 1;
        if c == '"' {
            start = pos;
            while pos < source.len && source[pos] != '"' {
                if source[pos] == '\\' && pos + 1 < source.len { pos += 1; }
                pos += 1;
            }
            tokens.push(Token { start: start, end: pos, kind: c, parent: parent });
            pos += 1;
        } else if c == '[' || c == '(' {
            tokens.push(Token { start: start, end: pos, kind: c, parent: parent });
            parent = tokens.len - 1;
        } else if c == ']' || c == ')' {
            tokens.push(Token { start: start, end: pos, kind: c, parent: parent });
            if parent >= 0 { parent = tokens[parent].parent; }
        } else {
            if c == '@' { start += 1; }
            while pos < source.len {
                let b = source[pos];
                if b <= 32 || b == '(' || b == ')' || b == '[' || b == ']' ||
                   b == ';' || b == '"' || b == '@' { break; }
                pos += 1;
            }
            tokens.push(Token { start: start, end: pos, kind: c, parent: parent });
        }
    }
}

fn named_token(index: Index&, language: i64, node: const u8[:], name: const u8[:], rank: i64) {
    if starts_with(node, "keyword_") { add(index, language, node[8..], name, rank); }
    else if starts_with(node, "kw_") { add(index, language, node[3..], name, rank); }
    else if node == "mutable_specifier" { add(index, language, "mut", name, rank); }
    else if node == "true" || node == "false" || node == "null" ||
            node == "none" || node == "nil" || node == "self" || node == "this" ||
            node == "crate" || node == "super" || node == "undefined" {
        if index.languages[language].name == "python" {
            if node == "true" { add(index, language, "True", name, rank); return; }
            if node == "false" { add(index, language, "False", name, rank); return; }
            if node == "none" { add(index, language, "None", name, rank); return; }
        }
        add(index, language, node, name, rank);
    }
}

fn predicate(index: Index&, language: i64, pattern: const u8[:], name: const u8[:], rank: i64) {
    // Enumerate a literal choice only when the entire regex has that shape.
    if pattern.len < 5 || !starts_with(pattern, "^(") || !ends_with(pattern, ")$") { return; }
    let words = pattern[2..pattern.len - 2];
    for b in words { if !ascii::is_alnum(b) && b != '_' && b != '|' { return; } }
    for word in split(words, '|') { add(index, language, word, name, rank); }
}

fn collect(index: Index&, language: i64, source: const u8[:], rank: i64) {
    var tokens: Token[>..] = [];
    tokenize(source, tokens);
    for token, i in tokens {
        if token.kind != '@' || i == 0 { continue; }
        let name = source[token.start..token.end];
        let before = tokens[i - 1];
        let weight = rank + (if before.parent < 0 { 4 } else { 2 });
        if before.kind == '"' { add(index, language, source[before.start..before.end], name, weight); }
        else if before.kind == ']' && before.parent >= 0 {
            for j in before.parent + 1..i - 1 {
                let item = tokens[j];
                if item.parent != before.parent { continue; }
                if item.kind == '"' { add(index, language, source[item.start..item.end], name, weight); }
                else if item.kind == '(' && j + 2 < i && tokens[j + 2].kind == ')' {
                    let node = tokens[j + 1];
                    named_token(index, language, source[node.start..node.end], name, weight);
                }
            }
        } else if before.kind == ')' && before.parent >= 0 && before.parent == i - 3 {
            let item = tokens[i - 2];
            named_token(index, language, source[item.start..item.end], name, weight);
        } else if before.kind == '#' {
            let op = source[before.start..before.end];
            for j in i + 1..tokens.len {
                let item = tokens[j];
                if item.kind != '"' { break; }
                let arg = source[item.start..item.end];
                if op == "#match?" { predicate(index, language, arg, name, rank + 1); }
                if op == "#any-of?" || op == "#eq?" { add(index, language, arg, name, rank + 1); }
            }
        }
    }
}

// Adds the languages that a query inherits from to those to read.
fn parents(text: const u8[:], queue: const u8[:][>..]&) {
    for line in split(text, '\n') {
        let trimmed = trim(line);
        if trimmed.len == 0 { continue; }
        if trimmed[0] != ';' { break; }
        let directive = trim(trimmed[1..]);
        if starts_with(directive, "inherits:") {
            for parent in split(directive[9..], ',') {
                let name = trim(parent);
                if position(queue, name) < 0 { queue.push(name); }
            }
        }
    }
}

// The place of a language, or -1 if it has no query.
fn compile(index: Index&, name: const u8[:]) -> i64 {
    for &language, i in index.languages { if language.name == name { return if language.known { i } else { -1 }; } }
    if !ts::query_directory(name) { return -1; }
    let id = index.languages.len;
    let language .= index.languages.push(Language {});
    language.name.append(name);
    var text: u8[>..] = [];
    var queue: const u8[:][>..] = [name];
    var i = 0;
    while i < queue.len {
        let start = text.len;
        if ts::bundled_query(queue[i], "highlights", text) {
            if i == 0 { language.known = true; }
            parents(text[start..], queue);
            collect(index, id, text[start..], if i == 0 { 8 } else { 0 });
        }
        i += 1;
    }
    if language.known { id } else { -1 }
}
