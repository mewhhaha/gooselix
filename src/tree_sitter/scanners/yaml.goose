// The external scanner of tree-sitter-yaml, from its scanner.cc and
// schema.generated.cc, see LICENSE-tree-sitter-yaml.
//
// Nearly every token is an external one, since what a line means depends on
// its indentation. Most tokens come in up to three forms that follow each
// other: one on the line of the last token, one on a new line that is indented
// more than the open collection, and one on a line that is indented the same.
namespace yaml_scanner;
import std;
import tree_sitter.lexer;
import tree_sitter.opcodes;

// Tokens, in the order of the grammar, which has names like R_BLK_SEQ_BGN,
// BR_BLK_SEQ_BGN and B_BLK_SEQ_BGN for the three forms. Here are the first.
const END_OF_FILE = 0;
const YAML_DIRECTIVE = 1;
const YAML_VERSION = 2;
const TAG_DIRECTIVE = 3;
const TAG_HANDLE = 4;
const TAG_PREFIX = 5;
const OTHER_DIRECTIVE = 6;
const OTHER_PARAMETER = 7;
const DOCUMENT_START = 8;
const DOCUMENT_END = 9;
const BLOCK_ITEM = 10;
const BLOCK_KEY = 13;
const BLOCK_VALUE = 16;
const IMPLICIT_VALUE = 19;
const LITERAL = 20;
const FOLDED = 22;
const BLOCK_TEXT = 24;          // only on a new line that is indented more
const FLOW_SEQUENCE = 25;
const FLOW_SEQUENCE_END = 28;
const FLOW_MAPPING = 30;
const FLOW_MAPPING_END = 33;
const FLOW_SEPARATOR = 35;
const FLOW_KEY = 37;
const FLOW_VALUE_AFTER_JSON = 39;
const FLOW_VALUE = 41;
const DOUBLE_QUOTE = 43;
const DOUBLE_QUOTED = 46;
const ESCAPED_LINE_END = 48;
const ESCAPE = 50;
const DOUBLE_QUOTE_END = 52;
const SINGLE_QUOTE = 54;
const SINGLE_QUOTED = 57;
const ESCAPED_QUOTE = 59;
const SINGLE_QUOTE_END = 61;
const PLAIN = 63;               // three forms in a block and two in a flow for each type
const LONG_PLAIN = 88;          // on several lines, two forms in a block and two in a flow
const TAG = 92;
const ANCHOR = 95;
const ANCHOR_NAME = 98;
const ALIAS = 99;
const ALIAS_NAME = 102;
const BLOCK_END = 103;
const COMMENT = 104;
const TYPE_FORMS = 5;

// Where a token is, which is also what to add to its first form.
const ON_LINE = 0;
const DEEPER = 1;
const LEVEL = 2;
const ELSEWHERE = 3;

// Kinds of open collections and block scalars.
const ROOT = 'r';
const MAPPING = 'm';
const SEQUENCE = 'q';
const STRING = 's';

const DONE = 1;
const STOPPED = 0;
const FAILED = -1;

// The state the way it is saved, a signed byte each: the row and the column
// where the last token ended, then the row and the column where the last
// possible key started and whether a tab came before it, and then the kind and
// the indentation of everything that is open.
const ROW = 0;
const COLUMN = 1;
const KEY_ROW = 2;
const KEY_COLUMN = 3;
const KEY_AFTER_TAB = 4;
const OPEN = 5;
let EMPTY: u8[OPEN] = [0, 0, 255, 255, 0];

root struct State {
    saved: u8[>..] = [0, 0, 255, 255, 0],
    // The rest is about the running scan.
    row: i64 = 0,
    column: i64 = 0,
    end_row: i64 = 0,
    end_column: i64 = 0,
    last: i64 = 0,              // the character before the next one
    scalar_state: i64 = 0,
    scalar: i64 = TEXT,         // the type of a plain scalar so far
}

// ---- types of plain scalars ----------------------------------------------

// In the order of their tokens.
const NULL = 0;
const BOOLEAN = 1;
const INTEGER = 2;
const FLOAT = 3;
const TEXT = 4;

// An automaton for the values null, true, .inf, 0x1F and the like. For each
// state, the first and the last character of a range and the next state.
const TYPE_STATES = 44;
const NO_STATE = -1;
let MOVES: const u8[:][TYPE_STATES] = [
    "..:6 00:37 FF:2 NN:16 TT:13 ff:17 nn:29 tt:26 ~~:35 ++:1 --:1 19:38", "..:7 09:38", "AA:9 aa:22", "AA:12 aa:12",
    "EE:36", "FF:41", "II:11 NN:3 ii:24 nn:18 09:42", "II:11 ii:24 09:42", "LL:35", "LL:14", "LL:8", "NN:5 nn:20", "NN:41",
    "RR:15 rr:28", "SS:4", "UU:4", "UU:10 uu:23", "aa:22", "aa:25", "ee:36", "ff:41", "ll:35", "ll:27", "ll:21", "nn:20", "nn:41",
    "rr:28", "ss:19", "uu:19", "uu:23", "++:32 --:32 09:43", "07:39", "09:43", "09:40 AF:40 af:40", "", "", "",
    "..:42 oo:31 xx:33 EE:30 ee:30 09:38", "..:42 EE:30 ee:30 09:38", "07:39", "09:40 AF:40 af:40", "",
    "EE:30 ee:30 09:42", "09:43"
];
let NEXT: u8[TYPE_STATES*128] = next_states();

fn next_states() -> u8[TYPE_STATES*128] {
    var table: u8[TYPE_STATES*128] = [0; TYPE_STATES*128];
    for moves, state in MOVES {
        for move in split(moves, ' ') {
            if move.len == 0 { continue; }
            let to, is_number = parse_int(move[3..]);
            assert(is_number);
            for ch in move[0]..move[1]+1 { table[state*128+ch] = to as! u8; }
        }
    }
    return table;
}

// What a scalar is that ends in a state.
fn type_of_state(state: i64) -> i64 {
    match state { 35 => NULL, 36 => BOOLEAN, 37..41 => INTEGER, 41..44 => FLOAT, _ => TEXT }
}

// Goes on with the character that was just read.
fn step_scalar(s: State&) {
    let ch = s.last;
    if s.scalar_state >= 0 {
        let next = if (ch as! u64) < 128 { NEXT[s.scalar_state*128+ch] } else { 0 };
        s.scalar = type_of_state(if next > 0 { next } else { s.scalar_state });
        s.scalar_state = if next > 0 { next } else { NO_STATE };
        if next > 0 { return; }
    }
    if ch != ' ' && !is_line_end(ch) && ch != 0 { s.scalar = TEXT; }
}

// ---- characters ----------------------------------------------------------

inline fn is_blank(ch: i64) -> bool { ch == ' ' || ch == '\t' }
inline fn is_line_end(ch: i64) -> bool { ch == '\n' || ch == '\r' }
inline fn is_white(ch: i64) -> bool { is_blank(ch) || is_line_end(ch) || ch == 0 }
inline fn is_digit(ch: i64) -> bool { ch >= '0' && ch <= '9' }
inline fn is_word(ch: i64) -> bool { code::classes(ch) & code::CLASS_BITS[0] != 0 || ch == '-' }
inline fn is_hex(ch: i64) -> bool { code::classes(ch) & code::CLASS_BITS[11] != 0 }
inline fn is_quotable(ch: i64) -> bool { ch >= ' ' || ch == '\t' }

// A character that is visible. Few are beyond ASCII.
inline fn is_plain(ch: i64) -> bool { (ch > ' ' && ch <= '~') || (ch > '~' && is_wide_plain(ch)) }

fn is_wide_plain(ch: i64) -> bool {
    ch == 0x85 || (ch >= 0xa0 && ch <= 0xd7ff) || (ch >= 0xe000 && ch <= 0xfefe) || (ch >= 0xff00 && ch <= 0xfffd) || ch >= 0x10000
}

fn is_flow_indicator(ch: i64) -> bool { ch == ',' || ch == '[' || ch == ']' || ch == '{' || ch == '}' }

fn is_indicator(ch: i64) -> bool {
    match ch { '-', '?', ':', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' => true, _ => is_flow_indicator(ch) }
}

inline fn is_safe(ch: i64, in_flow: bool) -> bool { is_plain(ch) && !(in_flow && is_flow_indicator(ch)) }

fn is_tag(ch: i64) -> bool {
    match ch { '#', ';', '/', '?', ':', '@', '&', '=', '+', '$', '_', '.', '~', '*', '\'', '(', ')' => true, _ => is_word(ch) }
}

fn is_uri(ch: i64) -> bool { is_tag(ch) || ch == ',' || ch == '!' || ch == '[' || ch == ']' }

// ---- state ---------------------------------------------------------------

fn create(s: State&) { s.saved.clear(); s.saved.append(EMPTY); }

// Returns -1 if more is open than can be saved.
fn serialize(s: const State&, out: u8[:]) -> i64 {
    if s.saved.len > code::BUFFER_SIZE { return -1; }
    out[..s.saved.len].copy_from(s.saved);
    s.saved.len
}

fn deserialize(s: State&, bytes: const u8[:]) {
    let state: const u8[:] = if bytes.len == 0 { EMPTY } else { bytes };
    if s.saved[..] == state { return; }
    s.saved.clear();
    s.saved.append(state);
}

inline fn number_at(s: const State&, at: i64) -> i64 { s.saved[at] as! i8 }

fn is_any_open(s: const State&) -> bool { s.saved.len > OPEN }
fn open_kind(s: const State&) -> i64 { if is_any_open(s) { s.saved[s.saved.len-2] } else { ROOT } }
fn open_indent(s: const State&) -> i64 { if is_any_open(s) { number_at(s, s.saved.len-1) } else { -1 } }
fn parent_indent(s: const State&) -> i64 { if s.saved.len > OPEN+2 { number_at(s, s.saved.len-3) } else { -1 } }

fn open(s: State&, kind: u8, indent: i64) {
    s.saved.push(kind);
    s.saved.push(indent as! u8);
}

// Notes where a possible key starts, if it is the first thing in its line.
fn note_key(s: State&, row: i64, column: i64, is_after_tab: bool) {
    if number_at(s, KEY_ROW) == row { return; }
    s.saved[KEY_ROW] = row as! u8;
    s.saved[KEY_COLUMN] = column as! u8;
    s.saved[KEY_AFTER_TAB] = if is_after_tab { 1 } else { 0 };
}

// ---- reading -------------------------------------------------------------

// Rows and columns have 16 bits and a sign.
inline fn advance(s: State&, l: sitter::Lexer&, skip: bool = false) {
    s.column = (s.column+1) as! i16;
    s.last = l.lookahead;
    sitter::advance(l, skip);
}

fn advance_line(s: State&, l: sitter::Lexer&, skip: bool = false) {
    s.row = (s.row+1) as! i16;
    s.column = 0;
    s.last = l.lookahead;
    sitter::advance(l, skip);
}

fn mark_end(s: State&, l: sitter::Lexer&) {
    s.end_row = s.row;
    s.end_column = s.column;
    sitter::mark_end(l);
}

// A token up to the last mark.
fn finish(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    s.saved[ROW] = s.end_row as! u8;
    s.saved[COLUMN] = s.end_column as! u8;
    l.result_symbol = token;
    true
}

fn finish_here(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    mark_end(s, l);
    finish(s, l, token)
}

// A token of the next character alone.
fn finish_next(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    advance(s, l);
    finish_here(s, l, token)
}

// Error recovery can ask for an end where nothing is open.
fn close(s: State&, l: sitter::Lexer&) -> bool {
    if !is_any_open(s) { return false; }
    s.saved.resize(s.saved.len-2, 0);
    finish(s, l, BLOCK_END)
}

fn skip_plain(s: State&, l: sitter::Lexer&) { while is_plain(l.lookahead) { advance(s, l); } }

fn skip_line(s: State&, l: sitter::Lexer&) { while !is_line_end(l.lookahead) && l.lookahead != 0 { advance(s, l); } }

// Whether --- or ... follows. Otherwise the token may end behind a part of it.
fn read_document_mark(s: State&, l: sitter::Lexer&) -> bool {
    let mark = l.lookahead;
    if mark != '-' && mark != '.' { return false; }
    advance(s, l);
    for _ in 2 {
        if l.lookahead != mark { mark_end(s, l); return false; }
        advance(s, l);
    }
    if is_white(l.lookahead) { return true; }
    mark_end(s, l);
    false
}

// ---- directives and tags -------------------------------------------------

fn read_word(s: State&, l: sitter::Lexer&, word: const u8[:]) -> bool {
    for ch in word {
        if l.lookahead != ch { return false; }
        advance(s, l);
    }
    is_white(l.lookahead)
}

fn scan_directive(s: State&, l: sitter::Lexer&) -> bool {
    advance(s, l);
    if l.lookahead == 'Y' && read_word(s, l, "YAML") { return finish_here(s, l, YAML_DIRECTIVE); }
    // No T can follow what was read of YAML but not accepted.
    if l.lookahead == 'T' && s.last == '%' && read_word(s, l, "TAG") { return finish_here(s, l, TAG_DIRECTIVE); }
    skip_plain(s, l);
    s.column > 1 && is_white(l.lookahead) && finish_here(s, l, OTHER_DIRECTIVE)
}

fn read_digits(s: State&, l: sitter::Lexer&) -> bool {
    let is_any = is_digit(l.lookahead);
    while is_digit(l.lookahead) { advance(s, l); }
    is_any
}

fn scan_version(s: State&, l: sitter::Lexer&) -> bool {
    let is_major = read_digits(s, l);
    if l.lookahead != '.' { return false; }
    advance(s, l);
    read_digits(s, l) && is_major && finish_here(s, l, YAML_VERSION)
}

// The rest of a tag handle after its exclamation mark.
fn read_handle(s: State&, l: sitter::Lexer&) -> bool {
    if l.lookahead != '!' {
        if !is_word(l.lookahead) { return true; }
        while is_word(l.lookahead) { advance(s, l); }
        if l.lookahead != '!' { return false; }
    }
    advance(s, l);
    true
}

fn scan_handle(s: State&, l: sitter::Lexer&) -> bool {
    if l.lookahead != '!' { return false; }
    advance(s, l);
    read_handle(s, l) && finish_here(s, l, TAG_HANDLE)
}

// One character, which can be written as % and two digits.
fn read_tag_character(s: State&, l: sitter::Lexer&, in_uri: bool) -> i64 {
    if if in_uri { is_uri(l.lookahead) } else { is_tag(l.lookahead) } { advance(s, l); return DONE; }
    if l.lookahead != '%' { return STOPPED; }
    mark_end(s, l);
    advance(s, l);
    for _ in 2 {
        if !is_hex(l.lookahead) { return FAILED; }
        advance(s, l);
    }
    DONE
}

fn read_tag_characters(s: State&, l: sitter::Lexer&, in_uri: bool) -> i64 {
    loop {
        let result = read_tag_character(s, l, in_uri);
        if result != DONE { return result; }
    }
}

fn finish_tag(s: State&, l: sitter::Lexer&, token: i64, in_uri: bool) -> bool {
    if read_tag_characters(s, l, in_uri) == STOPPED { mark_end(s, l); }
    finish(s, l, token)
}

fn scan_prefix(s: State&, l: sitter::Lexer&) -> bool {
    if l.lookahead == '!' { advance(s, l); }
    else if read_tag_character(s, l, false) != DONE { return false; }
    finish_tag(s, l, TAG_PREFIX, true)
}

fn scan_tag(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    advance(s, l);
    if is_white(l.lookahead) { return finish_here(s, l, token); }
    if l.lookahead == '<' {
        advance(s, l);
        if read_tag_character(s, l, true) != DONE || read_tag_characters(s, l, true) != STOPPED || l.lookahead != '>' { return false; }
        return finish_next(s, l, token);
    }
    if read_handle(s, l) && read_tag_character(s, l, false) != DONE { return false; }
    finish_tag(s, l, token, false)
}

fn scan_parameter(s: State&, l: sitter::Lexer&) -> bool {
    if !is_plain(l.lookahead) { return false; }
    skip_plain(s, l);
    finish_here(s, l, OTHER_PARAMETER)
}

// ---- anchors and quoted scalars ------------------------------------------

// & or *. The name is another token.
fn scan_reference(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    advance(s, l);
    is_safe(l.lookahead, true) && finish_here(s, l, token)
}

fn scan_reference_name(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    while is_safe(l.lookahead, true) { advance(s, l); }
    finish_here(s, l, token)
}

fn scan_escape(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    let digits = match l.lookahead {
        '0', 'a', 'b', 't', '\t', 'n', 'v', 'r', 'e', ' ', '"', '/', '\\', 'N', '_', 'L', 'P' => 0,
        'U' => 8, 'u' => 4, 'x' => 2, _ => -1,
    };
    if digits < 0 { return false; }
    advance(s, l);
    for _ in digits {
        if !is_hex(l.lookahead) { return false; }
        advance(s, l);
    }
    finish_here(s, l, token)
}

inline fn is_in_quotes(ch: i64, is_double: bool) -> bool { is_quotable(ch) && (if is_double { ch != '"' && ch != '\\' } else { ch != '\'' }) }

fn scan_quoted(s: State&, l: sitter::Lexer&, token: i64, is_double: bool) -> bool {
    if !is_in_quotes(l.lookahead, is_double) { return false; }
    if s.column == 0 && read_document_mark(s, l) { return finish_here(s, l, if s.last == '-' { DOCUMENT_START } else { DOCUMENT_END }); }
    advance(s, l);
    while is_in_quotes(l.lookahead, is_double) { advance(s, l); }
    finish_here(s, l, token)
}

// ---- block scalars -------------------------------------------------------

// The digit for the indentation in the header of a block scalar, less one, or
// -1 without one.
fn read_digit(s: State&, l: sitter::Lexer&) -> i64 {
    let ch: i64 = l.lookahead;
    if ch < '1' || ch > '9' { return -1; }
    advance(s, l);
    ch-'1'
}

// What to do with line breaks at the end may come before or after the digit.
fn read_sign(s: State&, l: sitter::Lexer&) -> bool {
    if l.lookahead != '+' && l.lookahead != '-' { return false; }
    advance(s, l);
    true
}

// The indentation of the first line that is not empty, but at least `least`.
fn read_indent(s: State&, l: sitter::Lexer&, least: i64) -> i64 {
    var indent = least;
    while is_blank(l.lookahead) { advance(s, l); }
    if l.lookahead == '#' { skip_line(s, l); }
    if is_line_end(l.lookahead) { advance_line(s, l); }
    while l.lookahead != 0 {
        if l.lookahead == ' ' { advance(s, l); continue; }
        if !is_line_end(l.lookahead) { return max(indent, s.column-1); }
        if s.column-1 < indent { break; }
        indent = s.column-1;
        advance_line(s, l);
    }
    indent
}

// | or > with its indicators.
fn scan_block_scalar(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    advance(s, l);
    let outer = open_indent(s);
    var digit = read_digit(s, l);
    if read_sign(s, l) && digit < 0 { digit = read_digit(s, l); }
    if !is_white(l.lookahead) { return false; }
    mark_end(s, l);
    open(s, STRING, if digit >= 0 { digit+outer } else { read_indent(s, l, outer) });
    finish(s, l, token)
}

fn scan_block_text(s: State&, l: sitter::Lexer&) -> bool {
    if !is_plain(l.lookahead) { return false; }
    if s.column == 0 && read_document_mark(s, l) { return close(s, l); }
    advance(s, l);
    mark_end(s, l);
    loop {
        if is_plain(l.lookahead) { skip_plain(s, l); mark_end(s, l); }
        if !is_blank(l.lookahead) { return finish(s, l, BLOCK_TEXT); }
        while is_blank(l.lookahead) { advance(s, l); }
    }
}

// ---- plain scalars -------------------------------------------------------

// Reads the part of a plain scalar that is on this line. What ends it is a
// colon before a space, a # after one, or a character that is not allowed.
fn read_plain_line(s: State&, l: sitter::Lexer&, in_flow: bool) -> i64 {
    if !is_safe(l.lookahead, in_flow) && !is_blank(l.lookahead) { return STOPPED; }
    var was_safe = is_safe(s.last, in_flow);
    // The token ends at the last character that is not a space. It is enough
    // to say so before one of the others.
    var is_marked = true;
    loop {
        let ch: i64 = l.lookahead;
        let safe = is_safe(ch, in_flow);
        if safe && ch != ':' && (ch != '#' || was_safe) {
            advance(s, l);
            step_scalar(s);
            is_marked = false;
            was_safe = true;
            continue;
        }
        if !is_marked { mark_end(s, l); is_marked = true; }
        if is_blank(ch) { advance(s, l); step_scalar(s); }
        else if ch == ':' {
            advance(s, l);
            if !is_safe(l.lookahead, in_flow) { return FAILED; }
            mark_end(s, l);
            step_scalar(s);
        } else { return DONE; }
        was_safe = safe;
    }
}

// Goes on to the next line that is not empty. False if that is not a part of
// the scalar.
fn read_plain_break(s: State&, l: sitter::Lexer&, indent: i64) -> bool {
    loop {
        if is_line_end(l.lookahead) { advance_line(s, l); }
        else if is_blank(l.lookahead) { advance(s, l); }
        else { break; }
    }
    l.lookahead != 0 && s.column > indent && !(s.column == 0 && read_document_mark(s, l))
}

// Returns false if no plain scalar starts here. Up to three characters have
// been read already to see whether they are an indicator.
fn read_plain(s: State&, l: sitter::Lexer&, start: const Start&, in_flow: bool) -> bool {
    let indent = open_indent(s);
    let first = start.first;
    s.scalar_state = 0;
    s.scalar = TEXT;
    if s.column == start.column { advance(s, l); }
    if s.column-start.column == 1 {
        let can_start = if first == '-' || first == '?' || first == ':' { is_safe(l.lookahead, in_flow) } else { is_plain(first) && !is_indicator(first) };
        if !can_start { return false; }
        step_scalar(s);
    } else { s.scalar_state = NO_STATE; }
    mark_end(s, l);
    loop {
        if !is_line_end(l.lookahead) && read_plain_line(s, l, in_flow) != DONE { return true; }
        if !is_line_end(l.lookahead) || !read_plain_break(s, l, indent) { return true; }
    }
}

// ---- scan ----------------------------------------------------------------

struct Start { row: i64, column: i64, first: i64, form: i64, is_after_tab: bool }

// Whether the form of a token is valid here. Few have all three.
inline fn is_valid(valid: const u8[:], token: i64, form: i64, forms: i64 = 2) -> bool { form < forms && valid[token+form] != 0 }

inline fn note_start(s: State&, start: const Start&) { note_key(s, start.row, start.column, start.is_after_tab); }

// Skips to the next token and counts the spaces before it. Returns true if
// this is the end of the scan, with the result in `found`.
fn skip_space(s: State&, l: sitter::Lexer&, valid: const u8[:], spaces: i64&, is_after_tab: bool&, found: bool&) -> bool {
    loop {
        if l.lookahead == ' ' {
            if !is_after_tab { spaces = (spaces+1) as! i16; }
            advance(s, l, true);
        } else if l.lookahead == '\t' {
            is_after_tab = true;
            advance(s, l, true);
        } else if is_line_end(l.lookahead) {
            is_after_tab = false;
            spaces = 0;
            advance_line(s, l, true);
        } else { break; }
    }
    if l.lookahead != '#' || is_valid(valid, DOUBLE_QUOTED, ON_LINE) || is_valid(valid, DOUBLE_QUOTED, DEEPER) ||
       is_valid(valid, SINGLE_QUOTED, ON_LINE) || is_valid(valid, SINGLE_QUOTED, DEEPER) { return false; }
    let in_text = valid[BLOCK_TEXT] != 0;
    if in_text && valid[BLOCK_END] != 0 && s.column <= open_indent(s) { found = close(s, l); return true; }
    let is_same_row = s.row == number_at(s, ROW);
    if !(if in_text { is_same_row } else { s.column == 0 || !is_same_row || s.column > number_at(s, COLUMN) }) { return false; }
    skip_line(s, l);
    found = finish_here(s, l, COMMENT);
    true
}

fn scan(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    s.row = number_at(s, ROW);
    s.column = number_at(s, COLUMN);
    s.last = 0;
    mark_end(s, l);
    var spaces = 0;
    var is_after_tab = false;
    var found = false;
    if skip_space(s, l, valid, spaces, is_after_tab, found) { return found; }
    if l.lookahead == 0 {
        if valid[BLOCK_END] != 0 { mark_end(s, l); return close(s, l); }
        return valid[END_OF_FILE] != 0 && finish_here(s, l, END_OF_FILE);
    }

    let indent = open_indent(s);
    if valid[BLOCK_END] != 0 && s.column <= indent && !is_after_tab && is_block_end(s, l.lookahead, indent) { return close(s, l); }
    let form = if s.row <= number_at(s, ROW) { ON_LINE } else if spaces > indent { DEEPER }
        else if spaces == indent && !is_after_tab { LEVEL } else { ELSEWHERE };
    let start = Start { row: s.row, column: s.column, first: l.lookahead, form: form, is_after_tab: is_after_tab };
    if scan_contents(s, l, valid, form, found) || scan_indicator(s, l, valid, start, found) { return found; }
    scan_plain(s, l, valid, start)
}

// Whether the next token is outside of the innermost collection. The items of
// a sequence may be indented like the key that it belongs to.
fn is_block_end(s: const State&, next: i64, indent: i64) -> bool {
    let outer = parent_indent(s);
    if indent == outer && open_kind(s) == SEQUENCE { s.column < indent || next != '-' } else { s.column <= outer || open_kind(s) == STRING }
}

// The tokens inside of directives, scalars and references. Returns true if
// nothing else is possible, with the result in `found`.
fn scan_contents(s: State&, l: sitter::Lexer&, valid: const u8[:], form: i64, found: bool&) -> bool {
    if form == ON_LINE {
        if valid[YAML_VERSION] != 0 { found = scan_version(s, l); return true; }
        if valid[TAG_HANDLE] != 0 { found = scan_handle(s, l); return true; }
        if valid[TAG_PREFIX] != 0 { found = scan_prefix(s, l); return true; }
        if valid[OTHER_PARAMETER] != 0 { found = scan_parameter(s, l); return true; }
    }
    found = true;
    if form == DEEPER && valid[BLOCK_TEXT] != 0 && scan_block_text(s, l) { return true; }
    if is_valid(valid, DOUBLE_QUOTED, form) && scan_quoted(s, l, DOUBLE_QUOTED+form, true) { return true; }
    if is_valid(valid, SINGLE_QUOTED, form) && scan_quoted(s, l, SINGLE_QUOTED+form, false) { return true; }
    if form != ON_LINE { return false; }
    if valid[ANCHOR_NAME] != 0 { found = scan_reference_name(s, l, ANCHOR_NAME); return true; }
    if valid[ALIAS_NAME] != 0 { found = scan_reference_name(s, l, ALIAS_NAME); return true; }
    false
}

// The tokens that start with an indicator. Returns false if a plain scalar is
// still possible, and true with the result in `found` otherwise.
fn scan_indicator(s: State&, l: sitter::Lexer&, valid: const u8[:], start: const Start&, found: bool&) -> bool {
    let form = start.form;
    found = false;
    match l.lookahead {
        '%' => {
            if start.column != 0 || valid[YAML_DIRECTIVE] == 0 { return false; }
            found = scan_directive(s, l);
            return true;
        },
        '*', '&' => {
            let token = if l.lookahead == '*' { ALIAS } else { ANCHOR };
            if !is_valid(valid, token, form, 3) { return false; }
            note_start(s, start);
            found = scan_reference(s, l, token+form);
            return true;
        },
        '!' => {
            if !is_valid(valid, TAG, form, 3) { return false; }
            note_start(s, start);
            found = scan_tag(s, l, TAG+form);
            return true;
        },
        '|', '>' => {
            let token = if l.lookahead == '|' { LITERAL } else { FOLDED };
            if !is_valid(valid, token, form) { return false; }
            found = scan_block_scalar(s, l, token+form);
            return true;
        },
        '\'' => {
            if scan_opening(s, l, valid, start, SINGLE_QUOTE, found) { return true; }
            if !is_valid(valid, SINGLE_QUOTE_END, form) { return false; }
            advance(s, l);
            found = if l.lookahead == '\'' { finish_next(s, l, ESCAPED_QUOTE+form) } else { finish_here(s, l, SINGLE_QUOTE_END+form) };
            return true;
        },
        '"' => {
            return scan_opening(s, l, valid, start, DOUBLE_QUOTE, found) || scan_closing(s, l, valid, form, DOUBLE_QUOTE_END, found);
        },
        '[' => { return scan_opening(s, l, valid, start, FLOW_SEQUENCE, found); },
        '{' => { return scan_opening(s, l, valid, start, FLOW_MAPPING, found); },
        ']' => { return scan_closing(s, l, valid, form, FLOW_SEQUENCE_END, found); },
        '}' => { return scan_closing(s, l, valid, form, FLOW_MAPPING_END, found); },
        ',' => { return scan_closing(s, l, valid, form, FLOW_SEPARATOR, found); },
        '\\' => { return scan_backslash(s, l, valid, form, found); },
        '?' => { return scan_question_mark(s, l, valid, start, found); },
        ':' => { return scan_colon(s, l, valid, start, found); },
        '-' => { return scan_dash(s, l, valid, start, found); },
        '.' => { return start.column == 0 && read_marks(s, l, '.', 3) && finish_document(s, l, valid, DOCUMENT_END, found); },
        _ => { return false; },
    }
}

fn scan_opening(s: State&, l: sitter::Lexer&, valid: const u8[:], start: const Start&, token: i64, found: bool&) -> bool {
    if !is_valid(valid, token, start.form, 3) { return false; }
    note_start(s, start);
    found = finish_next(s, l, token+start.form);
    true
}

fn scan_closing(s: State&, l: sitter::Lexer&, valid: const u8[:], form: i64, token: i64, found: bool&) -> bool {
    if !is_valid(valid, token, form) { return false; }
    found = finish_next(s, l, token+form);
    true
}

fn scan_backslash(s: State&, l: sitter::Lexer&, valid: const u8[:], form: i64, found: bool&) -> bool {
    let is_escape = is_valid(valid, ESCAPE, form);
    let is_break = is_valid(valid, ESCAPED_LINE_END, form);
    if !is_escape && !is_break { return false; }
    advance(s, l);
    found = if is_break && is_line_end(l.lookahead) { finish_here(s, l, ESCAPED_LINE_END+form) } else { is_escape && scan_escape(s, l, ESCAPE+form) };
    true
}

// An indicator that starts a collection, unless it continues one. A tab cannot
// indent a new one.
fn open_here(s: State&, l: sitter::Lexer&, start: const Start&, kind: u8, token: i64) -> bool {
    if start.form != LEVEL {
        if start.is_after_tab { return false; }
        open(s, kind, start.column);
    }
    finish_here(s, l, token+start.form)
}

fn scan_question_mark(s: State&, l: sitter::Lexer&, valid: const u8[:], start: const Start&, found: bool&) -> bool {
    let in_block = is_valid(valid, BLOCK_KEY, start.form, 3);
    if !in_block && !is_valid(valid, FLOW_KEY, start.form) { return false; }
    advance(s, l);
    if !is_white(l.lookahead) { return false; }
    found = if in_block { open_here(s, l, start, MAPPING, BLOCK_KEY) } else { finish_here(s, l, FLOW_KEY+start.form) };
    true
}

fn scan_colon(s: State&, l: sitter::Lexer&, valid: const u8[:], start: const Start&, found: bool&) -> bool {
    let form = start.form;
    if scan_closing(s, l, valid, form, FLOW_VALUE_AFTER_JSON, found) { return true; }
    let in_block = is_valid(valid, BLOCK_VALUE, form, 3);
    let is_implicit = form == ON_LINE && valid[IMPLICIT_VALUE] != 0;
    let in_flow = is_valid(valid, FLOW_VALUE, form);
    if !in_block && !is_implicit && !in_flow { return false; }
    advance(s, l);
    let next: i64 = l.lookahead;
    if is_white(next) && (in_block || is_implicit) {
        found = if in_block { open_here(s, l, start, MAPPING, BLOCK_VALUE) } else { finish_implicit_value(s, l) };
        return true;
    }
    if !in_flow || !(is_white(next) || next == ',' || next == ']' || next == '}') { return false; }
    found = finish_here(s, l, FLOW_VALUE+form);
    true
}

// The value of a key in the same line, which can be the first of a mapping.
fn finish_implicit_value(s: State&, l: sitter::Lexer&) -> bool {
    let column = number_at(s, KEY_COLUMN);
    if open_indent(s) != column {
        if number_at(s, KEY_AFTER_TAB) != 0 { return false; }
        open(s, MAPPING, column);
    }
    finish_here(s, l, IMPLICIT_VALUE)
}

fn scan_dash(s: State&, l: sitter::Lexer&, valid: const u8[:], start: const Start&, found: bool&) -> bool {
    let is_item = is_valid(valid, BLOCK_ITEM, start.form, 3);
    if !is_item && start.column != 0 { return false; }
    advance(s, l);
    if !is_white(l.lookahead) { return start.column == 0 && read_marks(s, l, '-', 2) && finish_document(s, l, valid, DOCUMENT_START, found); }
    if !is_item { return false; }
    if start.form == LEVEL && open_kind(s) == MAPPING { open(s, SEQUENCE, start.column); }
    found = open_here(s, l, start, SEQUENCE, BLOCK_ITEM);
    true
}

// The rest of --- or ...
fn read_marks(s: State&, l: sitter::Lexer&, mark: i32, count: i64) -> bool {
    for _ in count {
        if l.lookahead != mark { return false; }
        advance(s, l);
    }
    is_white(l.lookahead)
}

// Everything that is still open ends before the token.
fn finish_document(s: State&, l: sitter::Lexer&, valid: const u8[:], token: i64, found: bool&) -> bool {
    found = if valid[BLOCK_END] != 0 { close(s, l) } else { finish_here(s, l, token) };
    true
}

fn scan_plain(s: State&, l: sitter::Lexer&, valid: const u8[:], start: const Start&) -> bool {
    let form = start.form;
    let in_block = is_valid(valid, PLAIN+TYPE_FORMS*TEXT, form, 3);
    let in_flow = is_valid(valid, PLAIN+TYPE_FORMS*TEXT+3, form);
    let is_long_in_block = is_valid(valid, LONG_PLAIN, form);
    let is_long_in_flow = is_valid(valid, LONG_PLAIN+2, form);
    if !in_block && !in_flow && !is_long_in_block && !is_long_in_flow { return false; }
    if !read_plain(s, l, start, !in_block && !is_long_in_block) { return false; }
    let is_long = s.end_row != start.row;
    if if is_long { is_long_in_block } else { in_block } {
        note_start(s, start);
        return finish(s, l, (if is_long { LONG_PLAIN } else { PLAIN+TYPE_FORMS*s.scalar })+form);
    }
    if if is_long { is_long_in_flow } else { in_flow } {
        return finish(s, l, (if is_long { LONG_PLAIN+2 } else { PLAIN+TYPE_FORMS*s.scalar+3 })+form);
    }
    false
}
