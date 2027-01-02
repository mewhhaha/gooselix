// The external scanner for the text of tree-sitter-markdown, from the
// scanner.c of its inline grammar, see LICENSE-tree-sitter-markdown.
namespace markdown_inline_scanner;
import std;
import tree_sitter.lexer;
import tree_sitter.opcodes;

// Tokens, in the order of the grammar.
const ERROR = 0;
const TRIGGER_ERROR = 1;
const CODE_START = 2;
const CODE_CLOSE = 3;
const STAR_OPEN = 4;
const UNDERSCORE_OPEN = 5;
const STAR_CLOSE = 6;
const UNDERSCORE_CLOSE = 7;
const AFTER_BLANK = 8;              // not tokens, but what came before
const AFTER_PUNCTUATION = 9;
const STRIKE_OPEN = 10;
const STRIKE_CLOSE = 11;
const LATEX_START = 12;
const LATEX_CLOSE = 13;
const UNCLOSED_SPAN = 14;

// The state the way it is saved: whether the current run of emphasis marks
// opens, the lengths of the marks of an open code span and an open formula,
// and how many marks are left in the run.
const OPENS = 0;
const CODE_LENGTH = 1;
const LATEX_LENGTH = 2;
const LEFT = 3;
const SIZE = 4;
const IS_OPENING = 4;

root struct State { saved: u8[SIZE] = [0; SIZE] }

fn create(s: State&) { s.saved = [0; SIZE]; }

fn serialize(s: const State&, out: u8[:]) -> i64 {
    out[..SIZE].copy_from(s.saved);
    SIZE
}

fn deserialize(s: State&, bytes: const u8[:]) {
    if bytes.len < SIZE { create(s); } else { s.saved[..].copy_from(bytes[..SIZE]); }
}

inline fn is_blank(ch: i64) -> bool { ch == ' ' || ch == '\t' }
fn is_punctuation(ch: i64) -> bool { ch > ' ' && ch <= '~' && code::classes(ch) & code::CLASS_BITS[0] == 0 }

fn found(l: sitter::Lexer&, token: i64) -> bool {
    l.result_symbol = token;
    true
}

// The marks of a span, whose text has no other tokens. It only opens if the
// same number of marks follows somewhere. `length` is the place of their number
// in the state.
fn scan_span(s: State&, l: sitter::Lexer&, valid: const u8[:], length: i64, start: i64, close: i64) -> bool {
    let mark = l.lookahead;
    var level = 0;
    while l.lookahead == mark { level = (level+1) & 0xff; sitter::advance(l, false); }
    sitter::mark_end(l);
    if level == s.saved[length] && valid[close] != 0 { s.saved[length] = 0; return found(l, close); }
    if valid[start] == 0 { return false; }
    var run = 0;
    while !sitter::eof(l) {
        if l.lookahead == mark { run += 1; } else if run == level { break; } else { run = 0; }
        sitter::advance(l, false);
    }
    if run != level { return valid[UNCLOSED_SPAN] != 0 && found(l, UNCLOSED_SPAN); }
    s.saved[length] = level as! u8;
    found(l, start)
}

// One mark of emphasis. The first one of a run decides for all of them.
fn scan_emphasis(s: State&, l: sitter::Lexer&, valid: const u8[:], open: i64, close: i64) -> bool {
    let mark = l.lookahead;
    sitter::advance(l, false);
    let can_open = valid[open] != 0;
    let can_close = valid[close] != 0;
    let is_opening = s.saved[OPENS] & IS_OPENING != 0;
    if s.saved[LEFT] > 0 && ((is_opening && can_open) || can_close) {
        s.saved[LEFT] -= 1;
        if !(is_opening && can_open) { return found(l, close); }
        s.saved[OPENS] &= ~IS_OPENING;
        return found(l, open);
    }
    sitter::mark_end(l);
    var more = 0;
    while l.lookahead == mark { more += 1; sitter::advance(l, false); }
    if !can_open && !can_close { return false; }
    s.saved[LEFT] = more as! u8;
    decide(s, l, valid, open, close)
}

// Whether marks open or close depends on what is before and after them.
fn decide(s: State&, l: sitter::Lexer&, valid: const u8[:], open: i64, close: i64) -> bool {
    let is_before_blank = is_blank(l.lookahead) || l.lookahead == '\n' || l.lookahead == '\r' || sitter::eof(l);
    let is_before_punctuation = is_punctuation(l.lookahead);
    let is_after_blank = valid[AFTER_BLANK] != 0;
    let is_after_punctuation = valid[AFTER_PUNCTUATION] != 0;
    if valid[close] != 0 && !is_after_blank && (!is_after_punctuation || is_before_punctuation || is_before_blank) {
        s.saved[OPENS] &= ~IS_OPENING;
        return found(l, close);
    }
    if is_before_blank || (is_before_punctuation && !is_after_punctuation && !is_after_blank) { return false; }
    s.saved[OPENS] |= IS_OPENING;
    found(l, open)
}

fn scan(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if valid[TRIGGER_ERROR] != 0 { return found(l, ERROR); }
    match l.lookahead {
        '`' => scan_span(s, l, valid, CODE_LENGTH, CODE_START, CODE_CLOSE),
        '$' => scan_span(s, l, valid, LATEX_LENGTH, LATEX_START, LATEX_CLOSE),
        '*' => scan_emphasis(s, l, valid, STAR_OPEN, STAR_CLOSE),
        '_' => scan_emphasis(s, l, valid, UNDERSCORE_OPEN, UNDERSCORE_CLOSE),
        '~' => scan_emphasis(s, l, valid, STRIKE_OPEN, STRIKE_CLOSE),
        _ => false,
    }
}
