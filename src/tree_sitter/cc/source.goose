// Cursor over a generated parser.c. These files reach 90 MB and consist of
// a few regular tables, so they are read in one pass without a separate
// token list. The C compiler for scanners has a complete lexer of its own.
namespace generated;
import std;
import os;
import stdx.path;
import tree_sitter.cc.characters;

// What an identifier stands for.
enum Kind { Constant, CharacterSet }

struct Name { hash: u64, at: i64, len: i64, kind: Kind, value: i64 }

root struct Source {
    text: u8[>..] = [],     // ends in a zero byte
    at: i64 = 0,
    names: Name[>..] = [],
    slots: i32[>..] = [],   // open addressing, -1 for a free slot
    error: u8[>..] = [],
}

fn open(src: Source&, file: const u8[:]) -> bool {
    src.text.clear();
    if !path::regular(path::metadata(file)) || !path::load(file, src.text) { return false; }
    src.text.push(0);
    src.at = 0;
    src.names.clear();
    src.slots.clear();
    src.slots.resize(1 << 12, -1);
    src.error.clear();
    define(src, "false", 0);
    define(src, "true", 1);
    define(src, "NULL", 0);
    define(src, "ts_builtin_sym_end", 0);
    define(src, "ts_builtin_sym_error", 0xffff);
    true
}

// Leaves the reader. Only read_parser and the functions below it call this.
fn fail(src: Source&, what: const u8[:]) {
    var line = 1;
    for ch in src.text[..src.at] { if ch == '\n' { line += 1; } }
    format(src.error, "parser.c:", line, ": ", what);
    return false from read_parser;
}

// ---- names ---------------------------------------------------------------

fn word_hash(word: const u8[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325;
    for ch in word { h = (h ^ ch) * 0x100000001b3; }
    h ^ (h >> 29)
}

fn slot_of(src: const Source&, hash: u64, word: const u8[:]) -> i64 {
    let mask = src.slots.len-1;
    var slot = (hash as! i64) & mask;
    loop {
        let index: i64 = src.slots[slot];
        if index < 0 { return slot; }
        let name .= src.names[index];
        if name.hash == hash && src.text[name.at..name.at+name.len] == word { return slot; }
        slot = (slot+1) & mask;
    }
}

fn grow(src: Source&) {
    let size = src.slots.len*2;
    src.slots.clear();
    src.slots.resize(size, -1);
    for name, i in src.names {
        var slot = (name.hash as! i64) & (size-1);
        while src.slots[slot] >= 0 { slot = (slot+1) & (size-1); }
        src.slots[slot] = i as! i32;
    }
}

// Names are compared with the text, so built-in ones are appended to it.
fn define(src: Source&, word: const u8[:], value: i64) {
    let at = src.text.len;
    src.text.append(word);
    src.text.push(0);
    define_at(src, at, word.len, Kind.Constant, value);
}

fn define_at(src: Source&, at: i64, len: i64, kind: Kind, value: i64) {
    if (src.names.len+1)*2 > src.slots.len { grow(src); }
    let hash = word_hash(src.text[at..at+len]);
    let slot = slot_of(src, hash, src.text[at..at+len]);
    if src.slots[slot] < 0 {
        src.slots[slot] = src.names.len as! i32;
        src.names.push(Name { hash: hash, at: at, len: len, kind: kind, value: value });
    } else {
        let name .= src.names[src.slots[slot]];
        name.kind = kind;
        name.value = value;
    }
}

fn find_name(src: const Source&, word: const u8[:]) -> Name? {
    let index: i64 = src.slots[slot_of(src, word_hash(word), word)];
    if index < 0 { return null; }
    src.names[index]
}

// ---- tokens --------------------------------------------------------------

fn skip(src: Source&) {
    let text = src.text[..];
    var at = src.at;
    loop {
        while cc::CLASS[text[at]] == cc::SPACE { at += 1; }
        if text[at] != '/' { break; }
        if text[at+1] == '/' {
            while text[at] != '\n' && text[at] != 0 { at += 1; }
        } else if text[at+1] == '*' {
            at += 2;
            while text[at] != 0 && !(text[at] == '*' && text[at+1] == '/') { at += 1; }
            if text[at] != 0 { at += 2; }
        } else { break; }
    }
    src.at = at;
}

fn peek(src: Source&) -> u8 { skip(src); src.text[src.at] }

fn accept(src: Source&, ch: u8) -> bool {
    if peek(src) != ch { return false; }
    src.at += 1;
    true
}

fn expect(src: Source&, ch: u8) {
    if accept(src, ch) { return; }
    var what: u8[>..] = [];
    format(what, "expected ", [ch][..]);
    fail(src, what);
}

fn at_word(src: Source&) -> bool { let c = cc::CLASS[peek(src)]; c & cc::WORD != 0 && c & cc::DIGIT == 0 }

fn word(src: Source&) -> const u8[:] {
    if !at_word(src) { fail(src, "expected a name"); }
    let text = src.text[..];
    let first = src.at;
    var at = first;
    while cc::CLASS[text[at]] & cc::WORD != 0 { at += 1; }
    src.at = at;
    text[first..at]
}

fn accept_word(src: Source&, wanted: const u8[:]) -> bool {
    if !at_word(src) { return false; }
    let at = src.at;
    if word(src) == wanted { return true; }
    src.at = at;
    false
}

fn expect_word(src: Source&, wanted: const u8[:]) { if word(src) != wanted { fail(src, "unexpected name"); } }

fn accept_text(src: Source&, wanted: const u8[:]) -> bool {
    skip(src);
    let past = src.at+wanted.len;
    if past > src.text.len || src.text[src.at..past] != wanted { return false; }
    src.at = past;
    true
}

fn number(src: Source&) -> i64 {
    let text = src.text[..];
    var at = src.at;
    var value = 0;
    if text[at] == '0' && text[at+1]|32 == 'x' {
        at += 2;
        while ascii::hex_value(text[at]) >= 0 { value = value*16+ascii::hex_value(text[at]); at += 1; }
    } else {
        while cc::CLASS[text[at]] & cc::DIGIT != 0 { value = value*10+(text[at]-'0'); at += 1; }
    }
    while text[at]|32 == 'u' || text[at]|32 == 'l' { at += 1; }
    src.at = at;
    value
}

// The next character of a literal, and whether its escape gave a code point.
fn character(src: Source&) -> i64, bool {
    let ch: i64 = src.text[src.at];
    src.at += 1;
    if ch != '\\' { return ch, false; }
    var universal = false;
    let value = cc::decode_escape(src.text, src.at, universal);
    return value, universal;
}

// Adjacent literals form one string.
fn string(src: Source&, out: u8[>..]&) {
    expect(src, '"');
    loop {
        while src.text[src.at] != '"' {
            if src.text[src.at] == 0 { fail(src, "unterminated string"); }
            let ch, universal = character(src);
            if universal { push_utf8(out, ch); } else { out.push(ch as! u8); }
        }
        src.at += 1;
        if !accept(src, '"') { return; }
    }
}

// ---- constant expressions ------------------------------------------------

recursive fn value(src: Source&) -> i64 {
    let ch = peek(src);
    let class = cc::CLASS[ch];
    if class & cc::DIGIT != 0 { return number(src); }
    if class == cc::WORD { return named_value(src, word(src)); }
    if ch == '\'' {
        src.at += 1;
        let result, _ = character(src);
        expect(src, '\'');
        return result;
    }
    if ch == '-' { src.at += 1; return -value(src); }
    if ch != '(' { fail(src, "unsupported expression"); }
    src.at += 1;
    if at_word(src) {
        let mark = src.at;
        let name = word(src);
        // The generator casts only to the 16-bit types of parser.h.
        if name == "TSStateId" || name == "TSSymbol" || name == "uint16_t" {
            expect(src, ')');
            return value(src) & 0xffff;
        }
        src.at = mark;
    }
    let result = value(src);
    expect(src, ')');
    result
}

recursive fn named_value(src: Source&, name: const u8[:]) -> i64 {
    if peek(src) == '(' {
        src.at += 1;
        let argument = value(src);
        expect(src, ')');
        if name == "ACTIONS" || name == "STATE" { return argument; }
        if name == "SMALL_STATE" { return argument-constant(src, "LARGE_STATE_COUNT"); }
        fail(src, "unknown macro");
    }
    let found = find_name(src, name);
    guard found else { fail(src, "undefined name"); return 0; }
    if found.kind != Kind.Constant { fail(src, "expected a constant"); }
    found.value
}

// One of the counts at the top of the file. Symbols and states have 16 bits.
fn constant(src: Source&, name: const u8[:]) -> i64 {
    let found = find_name(src, name);
    guard found else { fail(src, name); return 0; }
    if found.value < 0 || found.value > 0x10000 { fail(src, name); }
    found.value
}

// ---- initializers --------------------------------------------------------

// Calls F() at each value of a braced list, F(index) with the position that
// a designator or the preceding value gives it.
fn each_item<F>(src: Source&) {
    expect(src, '{');
    var index = 0;
    while !accept(src, '}') {
        if accept(src, '[') {
            index = value(src);
            if index < 0 { fail(src, "negative index"); }
            expect(src, ']');
            expect(src, '=');
        }
        F(index);
        index += 1;
        if !accept(src, ',') { expect(src, '}'); break; }
    }
}

// Calls F(field) at each value of a structure with these fields, which the
// file may name or give in order.
fn each_field<F>(src: Source&, fields: const u8[:][:]) {
    each_member(src) { name, place =>
        let field = if name.len == 0 { place } else { position(fields, name) };
        if field < 0 || field >= fields.len { fail(src, "unknown field"); }
        F(field);
    };
}

// Calls F(name, position) at each value of a structure. The name is empty
// without a designator.
fn each_member<F>(src: Source&) {
    expect(src, '{');
    var position = 0;
    while !accept(src, '}') {
        let named = accept(src, '.');
        let first = src.at;
        if named { let _ = word(src); }
        let past = src.at;
        if named { expect(src, '='); }
        F(src.text[first..past], position);
        position += 1;
        if !accept(src, ',') { expect(src, '}'); break; }
    }
}

// Moves past the current expression and returns its last word.
fn skip_value(src: Source&) -> const u8[:] {
    var depth = 0;
    var first = 0;
    var past = 0;
    loop {
        if at_word(src) { let w = word(src); first = src.at-w.len; past = src.at; continue; }
        let ch = src.text[src.at];
        if ch == 0 { fail(src, "unexpected end of file"); }
        if depth == 0 && (ch == ',' || ch == '}' || ch == ';') { break; }
        if ch == '"' {
            var ignored: u8[>..] = [];
            string(src, ignored);
            continue;
        }
        if ch == '(' || ch == '[' || ch == '{' { depth += 1; }
        if ch == ')' || ch == ']' || ch == '}' { depth -= 1; }
        src.at += 1;
    }
    src.text[first..past]
}

fn skip_line(src: Source&) {
    let text = src.text[..];
    var at = src.at;
    while text[at] != 0 && text[at] != '\n' {
        if text[at] == '\\' && text[at+1] != 0 { at += 1; }
        at += 1;
    }
    src.at = at;
}
