// Cursor over a generated parser.c. These files reach 90 MB and consist of
// a few regular tables, so they are read in one pass without a separate
// token list. The C compiler for scanners has a complete lexer of its own.
namespace generated;
import std;
import os;
import stdx.path;

// What an identifier stands for.
const CONSTANT = 0;
const CHARACTER_SET = 1;

struct Name { hash: u64, at: i64, len: i64, kind: i64, value: i64 }

root struct Source {
    text: u8[>..] = [],     // ends in a zero byte
    at: i64 = 0,
    names: Name[>..] = [],
    slots: i32[>..] = [],   // open addressing, -1 for a free slot
    error: u8[>..] = [],
}

const SPACE = 1;
const WORD = 2;
const DIGIT = 4;
let CLASS: u8[256] = classes();

fn classes() -> u8[256] {
    var table: u8[256] = [0; 256];
    for ch in " \t\r\n\x0b\x0c" { table[ch] = SPACE; }
    for ch in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$" { table[ch] = WORD; }
    for ch in "0123456789" { table[ch] = WORD|DIGIT; }
    return table;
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
    define_at(src, at, word.len, CONSTANT, value);
}

fn define_at(src: Source&, at: i64, len: i64, kind: i64, value: i64) {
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
        while CLASS[text[at]] == SPACE { at += 1; }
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

fn at_word(src: Source&) -> bool { let c = CLASS[peek(src)]; c & WORD != 0 && c & DIGIT == 0 }

fn word(src: Source&) -> const u8[:] {
    if !at_word(src) { fail(src, "expected a name"); }
    let text = src.text[..];
    let first = src.at;
    var at = first;
    while CLASS[text[at]] & WORD != 0 { at += 1; }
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

fn hex_digit(ch: u8) -> i64 {
    if ch >= '0' && ch <= '9' { return ch-'0'; }
    let low = ch|32;
    if low >= 'a' && low <= 'f' { return low-'a'+10; }
    -1
}

fn number(src: Source&) -> i64 {
    let text = src.text[..];
    var at = src.at;
    var value = 0;
    if text[at] == '0' && text[at+1]|32 == 'x' {
        at += 2;
        while hex_digit(text[at]) >= 0 { value = value*16+hex_digit(text[at]); at += 1; }
    } else {
        while CLASS[text[at]] & DIGIT != 0 { value = value*10+(text[at]-'0'); at += 1; }
    }
    while text[at]|32 == 'u' || text[at]|32 == 'l' { at += 1; }
    src.at = at;
    value
}

// The character of a literal, past its opening quote and up to the next
// one. A string can put several in sequence.
fn escaped(src: Source&) -> i64 {
    let text = src.text[..];
    let ch = text[src.at];
    src.at += 1;
    if ch != '\\' { return ch; }
    let kind = text[src.at];
    src.at += 1;
    if kind == 'x' {
        var value = 0;
        while hex_digit(text[src.at]) >= 0 { value = value*16+hex_digit(text[src.at]); src.at += 1; }
        return value;
    }
    if kind >= '0' && kind <= '7' {
        var value: i64 = kind-'0';
        for _ in 2 {
            let digit = text[src.at];
            if digit < '0' || digit > '7' { break; }
            value = value*8+(digit-'0');
            src.at += 1;
        }
        return value;
    }
    match kind {
        'n' => '\n', 't' => '\t', 'r' => '\r', 'a' => 7, 'b' => 8, 'v' => 11, 'f' => 12, 'e' => 27,
        _ => kind,
    }
}

fn string(src: Source&, out: u8[>..]&) {
    expect(src, '"');
    loop {
        while src.text[src.at] != '"' {
            if src.text[src.at] == 0 { fail(src, "unterminated string"); }
            let universal = src.text[src.at] == '\\' && src.text[src.at+1]|32 == 'u';
            let ch = if universal { universal_character(src) } else { escaped(src) };
            if universal { push_utf8(out, ch); } else { out.push(ch as! u8); }
        }
        src.at += 1;
        if !accept(src, '"') { return; }
    }
}

fn universal_character(src: Source&) -> i64 {
    let digits = if src.text[src.at+1] == 'u' { 4 } else { 8 };
    src.at += 2;
    var value = 0;
    for _ in digits {
        let digit = hex_digit(src.text[src.at]);
        if digit < 0 { fail(src, "bad character escape"); }
        value = value*16+digit;
        src.at += 1;
    }
    value
}

// ---- constant expressions ------------------------------------------------

recursive fn value(src: Source&) -> i64 {
    let ch = peek(src);
    let class = CLASS[ch];
    if class & DIGIT != 0 { return number(src); }
    if class == WORD { return named_value(src, word(src)); }
    if ch == '\'' {
        src.at += 1;
        let result = escaped(src);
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
    if found.kind != CONSTANT { fail(src, "expected a constant"); }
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

// Calls F(name, position) at each value of a structure. The name is empty
// without a designator.
fn each_field<F>(src: Source&) {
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
