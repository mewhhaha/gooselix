// Reads C tokens from the text of the innermost open file.
namespace cc;
import std;
import os;
import tree_sitter.cc.unit;

const SPACE = 1;
const WORD = 2;
const DIGIT = 4;
let CLASS: u8[256] = classes();

fn classes() -> u8[256] {
    var table: u8[256] = [0; 256];
    for ch in " \t\r\n\x0b\x0c" { table[ch] = SPACE; }
    for ch in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$" { table[ch] = WORD; }
    for ch in "0123456789" { table[ch] = WORD|DIGIT; }
    for ch in 128..256 { table[ch] = WORD; }
    return table;
}

// Punctuators as they appear in Token.word.
const ELLIPSIS = 0x2e2e2e;
const ARROW = 0x3e2d;
const INCREMENT = 0x2b2b;
const DECREMENT = 0x2d2d;
const SHIFT_LEFT = 0x3c3c;
const SHIFT_RIGHT = 0x3e3e;
const LESS_EQUAL = 0x3d3c;
const GREATER_EQUAL = 0x3d3e;
const EQUAL = 0x3d3d;
const NOT_EQUAL = 0x3d21;
const AND_AND = 0x2626;
const OR_OR = 0x7c7c;
const PASTE = 0x2323;
const SCOPE = 0x3a3a;
const ADD_ASSIGN = 0x3d2b;
const SUB_ASSIGN = 0x3d2d;
const MUL_ASSIGN = 0x3d2a;
const DIV_ASSIGN = 0x3d2f;
const MOD_ASSIGN = 0x3d25;
const AND_ASSIGN = 0x3d26;
const OR_ASSIGN = 0x3d7c;
const XOR_ASSIGN = 0x3d5e;
const SHL_ASSIGN = 0x3d3c3c;
const SHR_ASSIGN = 0x3d3e3e;

fn punctuator_length(text: const u8[:], at: i64) -> i64 {
    let a = text[at];
    let b = text[at+1];
    let c = text[at+2];
    if a == '.' && b == '.' && c == '.' { return 3; }
    if (a == '<' || a == '>') && b == a { return if c == '=' { 3 } else { 2 }; }
    if a == '-' && b == '>' { return 2; }
    if (a == '+' || a == '-' || a == '&' || a == '|' || a == '#' || a == ':') && b == a { return 2; }
    if b == '=' && (a == '<' || a == '>' || a == '=' || a == '!' || a == '+' || a == '-' || a == '*' ||
                    a == '/' || a == '%' || a == '&' || a == '|' || a == '^') { return 2; }
    1
}

// More text than any scanner has. Macros and includes can repeat a little
// of it without end.
const MAX_TEXT = 1 << 27;

fn make_room(u: Unit&, more: i64) { if more > MAX_TEXT-u.text.len { fail_at(u, Token {}, "the scanner is too large"); } }

// Line continuations disappear here. The next line end makes up for the
// lost line numbers.
fn load_text(u: Unit&, text: const u8[:]) -> i64 {
    make_room(u, text.len);
    let at = u.text.len;
    var owed = 0;
    var i = 0;
    while i < text.len {
        let ch = text[i];
        if ch == '\\' && i+1 < text.len && (text[i+1] == '\n' || (text[i+1] == '\r' && i+2 < text.len && text[i+2] == '\n')) {
            i += if text[i+1] == '\n' { 2 } else { 3 };
            owed += 1;
            continue;
        }
        u.text.push(ch);
        if ch == '\n' { while owed > 0 { u.text.push('\n'); owed -= 1; } }
        i += 1;
    }
    u.text.append("\n\0\0\0");
    at
}

fn skip_blanks(u: Unit&, file: File&) -> bool {
    let text = u.text[..];
    var at = file.at;
    let first = at;
    loop {
        let ch = text[at];
        if CLASS[ch] == SPACE {
            if ch == '\n' { file.line += 1; file.starts_line = true; }
            at += 1;
        } else if ch == '/' && text[at+1] == '/' {
            while text[at] != '\n' && at < file.past { at += 1; }
        } else if ch == '/' && text[at+1] == '*' {
            at += 2;
            while at < file.past && !(text[at] == '*' && text[at+1] == '/') {
                if text[at] == '\n' { file.line += 1; }
                at += 1;
            }
            at = min(at+2, file.past);
        } else { break; }
    }
    file.at = at;
    at > first
}

// The next raw token of a file, END at its end. Directives are not
// recognized here.
fn read_token(u: Unit&, file: File&, index: i64) -> Token {
    let spaced = skip_blanks(u, file);
    var token = Token { file: index as u16, at: file.at as i32, line: file.line as i32, .. };
    if spaced { token.flags |= AFTER_SPACE; }
    if file.starts_line { token.flags |= STARTS_LINE; file.starts_line = false; }
    if file.at >= file.past { token.flags |= STARTS_LINE; return token; }
    let text = u.text[..];
    let first = file.at;
    let ch = text[first];
    var past = first+1;
    if CLASS[ch] & DIGIT != 0 || (ch == '.' && CLASS[text[first+1]] & DIGIT != 0) {
        token.kind = NUMBER;
        while CLASS[text[past]] & WORD != 0 || text[past] == '.' ||
              ((text[past] == '+' || text[past] == '-') && exponent(text[past-1])) { past += 1; }
    } else if CLASS[ch] == WORD {
        while CLASS[text[past]] & WORD != 0 { past += 1; }
        token.kind = NAME;
        // Prefixes of character and string literals: L, u, U and u8.
        if past-first <= 2 && (text[past] == '"' || text[past] == '\'') &&
           (ch == 'L' || ch == 'u' || ch == 'U') && (past-first == 1 || text[first+1] == '8') {
            token.kind = if text[past] == '"' { STRING } else { CHARACTER };
            past = literal_end(u, token, past);
        } else { token.word = intern(u, first, past-first); }
    } else if ch == '"' || ch == '\'' {
        token.kind = if ch == '"' { STRING } else { CHARACTER };
        past = literal_end(u, token, first);
    } else {
        token.kind = PUNCTUATION;
        past = first+punctuator_length(text, first);
        for i in past-first { token.word |= (text[first+i] as i32) << (i*8); }
    }
    token.len = (past-first) as i32;
    file.at = past;
    token
}

fn exponent(ch: u8) -> bool { ch|32 == 'e' || ch|32 == 'p' }

// An apostrophe in skipped or comment-like text needs no closing one, so
// a literal just ends with its line.
fn literal_end(u: Unit&, token: Token, quote: i64) -> i64 {
    let text = u.text[..];
    var at = quote+1;
    while text[at] != text[quote] {
        if text[at] == '\n' || text[at] == 0 { return at; }
        at += if text[at] == '\\' { 2 } else { 1 };
    }
    at+1
}

fn is_punctuator(token: Token, word: i64) -> bool { token.kind == PUNCTUATION && token.word == word }
fn is_name(token: Token, word: i64) -> bool { token.kind == NAME && token.word == word }

// ---- literals ------------------------------------------------------------

fn hex_value(ch: u8) -> i64 {
    if ch >= '0' && ch <= '9' { return ch-'0'; }
    let low = ch|32;
    if low >= 'a' && low <= 'f' { return low-'a'+10; }
    -1
}

fn decode_character(text: const u8[:], at: i64&) -> i64 {
    let a: i64 = text[at];
    at += 1;
    if a < 0xc0 { return a; }
    let extra = if a < 0xe0 { 1 } else if a < 0xf0 { 2 } else { 3 };
    var value = a & (0x3f >> extra);
    for _ in extra {
        if at >= text.len { break; }
        value = value << 6 | (text[at] & 63);
        at += 1;
    }
    value
}

// The value after a backslash. \u and \U give code points, the rest give
// single units.
fn decode_escape(text: const u8[:], at: i64&, universal: bool&) -> i64 {
    let kind = text[at];
    at += 1;
    universal = kind == 'u' || kind == 'U';
    if kind == 'x' || universal {
        let limit = if kind == 'x' { 16 } else if kind == 'u' { 4 } else { 8 };
        var value = 0;
        var digits = 0;
        while digits < limit && at < text.len && hex_value(text[at]) >= 0 {
            value = value*16+hex_value(text[at]);
            at += 1;
            digits += 1;
        }
        return value;
    }
    if kind >= '0' && kind <= '7' {
        var value: i64 = kind-'0';
        for _ in 2 {
            if at >= text.len || text[at] < '0' || text[at] > '7' { break; }
            value = value*8+(text[at]-'0');
            at += 1;
        }
        return value;
    }
    match kind {
        'n' => '\n', 't' => '\t', 'r' => '\r', 'a' => 7, 'b' => 8, 'v' => 11, 'f' => 12, 'e' => 27,
        _ => kind,
    }
}

fn opening_quote(text: const u8[:]) -> i64 {
    if text[0] == '"' || text[0] == '\'' { 0 } else if text[1] == '8' { 2 } else { 1 }
}

fn check_closed(u: Unit&, token: Token) {
    let text = spelling(u, token);
    let quote = opening_quote(text);
    var at = quote+1;
    while at < text.len && text[at] != text[quote] { at += if text[at] == '\\' { 2 } else { 1 }; }
    if at >= text.len { fail_at(u, token, "missing closing quote"); }
}

// Calls F(value, code point) for each unit between the quotes. A wide
// literal has code points where a narrow one has the bytes of UTF-8.
fn each_unit<F>(text: const u8[:], wide: bool) {
    let quote = opening_quote(text);
    let body = text[quote+1..text.len-1];
    var at = 0;
    while at < body.len {
        if body[at] == '\\' {
            at += 1;
            var universal = false;
            let value = decode_escape(body, at, universal);
            F(value, universal);
        } else if wide { F(decode_character(body, at), false); }
        else { F(body[at] as i64, false); at += 1; }
    }
}

fn is_wide(text: const u8[:]) -> bool { text[0] == 'L' || text[0] == 'U' || (text[0] == 'u' && text[1] != '8') }

fn character_value(u: Unit&, token: Token) -> i64 {
    check_closed(u, token);
    let text = spelling(u, token);
    let wide = is_wide(text);
    var result = 0;
    var units = 0;
    each_unit(text, wide) { value, _ =>
        // Several characters in one constant combine as GCC does it.
        result = if units == 0 { value } else { result << 8 | (value & 255) };
        units += 1;
    };
    if !wide && units == 1 { return result as! i8; }
    result as! i32
}
