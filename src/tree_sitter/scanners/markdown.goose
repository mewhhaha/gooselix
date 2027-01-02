// The external scanner for the blocks of tree-sitter-markdown, from its
// scanner.c, see LICENSE-tree-sitter-markdown.
//
// At the start of a line it goes through the open blocks and finds out which
// of them the line continues. A line break inside a paragraph reads on into
// the next line to see whether a new block starts there.
namespace markdown_scanner;
import std;
import tree_sitter.lexer;
import tree_sitter.opcodes;

// Tokens, in the order of the grammar.
const LINE_ENDING = 0;
const SOFT_LINE_ENDING = 1;
const BLOCK_CLOSE = 2;
const BLOCK_CONTINUATION = 3;
const BLOCK_QUOTE_START = 4;
const INDENTED_CHUNK_START = 5;
const ATX_H1_MARKER = 6;            // six levels
const SETEXT_H1_UNDERLINE = 12;
const SETEXT_H2_UNDERLINE = 13;
const THEMATIC_BREAK = 14;
const LIST_MARKER_MINUS = 15;
const LIST_MARKER_PLUS = 16;
const LIST_MARKER_STAR = 17;
const LIST_MARKER_PARENTHESIS = 18;
const LIST_MARKER_DOT = 19;
const DONT_INTERRUPT = 5;           // from a list marker to the one that cannot end a paragraph
const FENCE_START_BACKTICK = 25;
const FENCE_START_TILDE = 26;
const BLANK_LINE_START = 27;
const FENCE_END_BACKTICK = 28;
const FENCE_END_TILDE = 29;
const HTML_BLOCK_1_START = 30;
const HTML_BLOCK_1_END = 31;
const HTML_BLOCK_2_START = 32;
const HTML_BLOCK_3_START = 33;
const HTML_BLOCK_4_START = 34;
const HTML_BLOCK_5_START = 35;
const HTML_BLOCK_6_START = 36;
const HTML_BLOCK_7_START = 37;
const CLOSE_BLOCK = 38;
const NO_INDENTED_CHUNK = 39;
const ERROR = 40;
const TRIGGER_ERROR = 41;
const TOKEN_EOF = 42;
const MINUS_METADATA = 43;
const PLUS_METADATA = 44;
const PIPE_TABLE_START = 45;
const PIPE_TABLE_LINE_ENDING = 46;
const TOKEN_COUNT = 47;

// What can end a paragraph without a blank line.
let INTERRUPTS: u8[TOKEN_COUNT] = flags_of([
    BLOCK_QUOTE_START, ATX_H1_MARKER, ATX_H1_MARKER+1, ATX_H1_MARKER+2, ATX_H1_MARKER+3, ATX_H1_MARKER+4, ATX_H1_MARKER+5,
    SETEXT_H1_UNDERLINE, SETEXT_H2_UNDERLINE, THEMATIC_BREAK,
    LIST_MARKER_MINUS, LIST_MARKER_PLUS, LIST_MARKER_STAR, LIST_MARKER_PARENTHESIS, LIST_MARKER_DOT,
    FENCE_START_BACKTICK, FENCE_START_TILDE, BLANK_LINE_START,
    HTML_BLOCK_1_START, HTML_BLOCK_2_START, HTML_BLOCK_3_START, HTML_BLOCK_4_START, HTML_BLOCK_5_START, HTML_BLOCK_6_START,
    PIPE_TABLE_START
]);

// Kinds of open blocks. Those from LIST_ITEM on are list items whose lines
// have to be indented by 2 and more columns. The parser itself finds the end
// of an ANONYMOUS block.
const BLOCK_QUOTE = 0;
const INDENTED_CODE = 1;
const LIST_ITEM = 2;
const FENCED_CODE = 18;
const ANONYMOUS = 19;

// Flags.
const MATCHING = 1;                 // the open blocks are yet to be found in this line
const AFTER_SOFT_BREAK = 2;         // the last line break was inside a paragraph
const CLOSING = 16;                 // the last block ends with this line

// A state is the flags, the number of blocks that were found in this line, the
// indentation that no block has used up yet, the column modulo 4, the length
// of the fence of the open code block, and four bytes for each open block.
const HEADER = 5;
const BLOCK_SIZE = 4;

root struct State {
    saved: u8[>..] = [0, 0, 0, 0, 0],   // only the blocks are up to date
    flags: i64 = 0,
    matched: i64 = 0,
    indentation: i64 = 0,           // in one byte, like `fence`
    column: i64 = 0,
    fence: i64 = 0,
    is_trying: bool = false,        // reading ahead, where nothing opens or ends
}

// HTML blocks of two kinds start with one of these elements.
const RAW_NAMES = "pre script style";
const BLOCK_NAMES = "address article aside base basefont blockquote body caption center col colgroup dd details dialog dir div dl dt fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6 head header hr html iframe legend li link main menu menuitem nav noframes ol optgroup option p param section source summary table tbody td tfoot th thead title tr track ul";
const MOST_NAME = 10;

fn flags_of(tokens: const i64[:]) -> u8[TOKEN_COUNT] {
    var flags: u8[TOKEN_COUNT] = [0; TOKEN_COUNT];
    for token in tokens { flags[token] = 1; }
    return flags;
}

// ---- state ---------------------------------------------------------------

fn create(s: State&) { restore(s, [0, 0, 0, 0, 0]); }

fn save_header(s: State&) {
    s.saved[0] = s.flags as! u8;
    s.saved[1] = s.matched as! u8;
    s.saved[2] = s.indentation as! u8;
    s.saved[3] = s.column as! u8;
    s.saved[4] = s.fence as! u8;
}

// Returns -1 if more is open than can be saved.
fn serialize(s: State&, out: u8[:]) -> i64 {
    if s.saved.len > code::BUFFER_SIZE { return -1; }
    save_header(s);
    out[..s.saved.len].copy_from(s.saved);
    s.saved.len
}

fn deserialize(s: State&, bytes: const u8[:]) {
    if bytes.len < HEADER { create(s); return; }
    save_header(s);
    if s.saved[..] != bytes { restore(s, bytes); }
}

fn restore(s: State&, bytes: const u8[:]) {
    s.saved.clear();
    s.saved.append(bytes);
    s.flags = bytes[0];
    s.matched = bytes[1];
    s.indentation = bytes[2];
    s.column = bytes[3];
    s.fence = bytes[4];
}

inline fn has_flag(s: const State&, flag: i64) -> bool { s.flags & flag != 0 }
fn set_flag(s: State&, flag: i64, is_set: bool) { s.flags = if is_set { s.flags | flag } else { s.flags & ~flag }; }

inline fn block_count(s: const State&) -> i64 { (s.saved.len-HEADER)/BLOCK_SIZE }

// No block needs more than two of its bytes.
fn block_at(s: const State&, i: i64) -> i64 {
    let at = HEADER+i*BLOCK_SIZE;
    s.saved[at] | ((s.saved[at+1] as i64) << 8)
}

fn open(s: State&, kind: i64) {
    if s.is_trying { return; }
    s.saved.append([kind as! u8, (kind >> 8) as! u8, 0, 0]);
}

fn close_last(s: State&) { s.saved.resize(s.saved.len-BLOCK_SIZE, 0); }

fn is_all_matched(s: const State&) -> bool { s.matched == block_count(s) }

// ---- reading -------------------------------------------------------------

inline fn is_blank(ch: i64) -> bool { ch == ' ' || ch == '\t' }
inline fn is_line_end(ch: i64) -> bool { ch == '\n' || ch == '\r' }
inline fn is_digit(ch: i64) -> bool { ch >= '0' && ch <= '9' }
inline fn is_alphanumeric(ch: i64) -> bool { code::classes(ch) & code::CLASS_BITS[0] != 0 }
inline fn is_letter(ch: i64) -> bool { is_alphanumeric(ch) && !is_digit(ch) }
fn is_punctuation(ch: i64) -> bool { ch > ' ' && ch <= '~' && !is_alphanumeric(ch) }

// Returns how many columns the character takes, where a tab goes on to the
// next multiple of 4.
inline fn advance(s: State&, l: sitter::Lexer&) -> i64 {
    let is_tab = l.lookahead == '\t';
    let size = if is_tab { 4-s.column } else { 1 };
    s.column = if is_tab { 0 } else { (s.column+1) & 3 };
    sitter::advance(l, false);
    size
}

// Returns the width of the blanks, in one byte.
fn read_blanks(s: State&, l: sitter::Lexer&) -> i64 {
    var width = 0;
    while is_blank(l.lookahead) { width += advance(s, l); }
    width & 0xff
}

fn read_indentation(s: State&, l: sitter::Lexer&) {
    if is_blank(l.lookahead) { s.indentation = (s.indentation+read_blanks(s, l)) & 0xff; }
}

fn read_line_end(s: State&, l: sitter::Lexer&) {
    let is_return = l.lookahead == '\r';
    advance(s, l);
    if is_return && l.lookahead == '\n' { advance(s, l); }
}

fn read_line(s: State&, l: sitter::Lexer&) { while !is_line_end(l.lookahead) && !sitter::eof(l) { advance(s, l); } }

// Returns the number of the same characters.
fn read_run(s: State&, l: sitter::Lexer&, ch: i64) -> i64 {
    var count = 0;
    while l.lookahead == ch { count += 1; advance(s, l); }
    count
}

fn read_word(s: State&, l: sitter::Lexer&, word: const u8[:]) -> bool {
    for ch in word {
        if l.lookahead != ch { return false; }
        advance(s, l);
    }
    true
}

fn mark_end(s: const State&, l: sitter::Lexer&) { if !s.is_trying { sitter::mark_end(l); } }

fn found(l: sitter::Lexer&, token: i64) -> bool {
    l.result_symbol = token;
    true
}

fn found_block(s: State&, l: sitter::Lexer&, token: i64, kind: i64) -> bool {
    open(s, kind);
    found(l, token)
}

// A token that is the whole line.
fn found_line(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    mark_end(s, l);
    s.indentation = 0;
    found(l, token)
}

// ---- open blocks ---------------------------------------------------------

// Whether the line goes on with this block. Reads what belongs to it, which is
// indentation or the mark of a quote.
fn match_block(s: State&, l: sitter::Lexer&, kind: i64) -> bool {
    if kind == FENCED_CODE || kind == ANONYMOUS { return true; }
    if kind == BLOCK_QUOTE { return match_quote(s, l); }
    if kind > ANONYMOUS { return false; }
    let width = if kind == INDENTED_CODE { 4 } else { kind-LIST_ITEM+2 };
    while s.indentation < width && is_blank(l.lookahead) { s.indentation += advance(s, l); }
    let is_empty = is_line_end(l.lookahead);
    if s.indentation >= width && !(is_empty && kind == INDENTED_CODE) { s.indentation -= width; return true; }
    if !is_empty || kind == INDENTED_CODE { return false; }
    s.indentation = 0;
    true
}

fn match_quote(s: State&, l: sitter::Lexer&) -> bool {
    read_indentation(s, l);
    if l.lookahead != '>' { return false; }
    read_quote_mark(s, l);
    true
}

// The mark takes one column of the blanks after it.
fn read_quote_mark(s: State&, l: sitter::Lexer&) {
    advance(s, l);
    s.indentation = if is_blank(l.lookahead) { advance(s, l)-1 } else { 0 };
}

// Goes on with as many blocks as it can. If there are none, the last one ends,
// unless this is the next line of a paragraph. C crashes if none is open, which
// happens in damaged text.
fn match_blocks(s: State&, l: sitter::Lexer&) -> bool {
    let count = block_count(s);
    let first = s.matched;
    while s.matched < count {
        if s.matched == count-1 && has_flag(s, CLOSING) {
            if s.matched == first { set_flag(s, CLOSING, false); }
            break;
        }
        if !match_block(s, l, block_at(s, s.matched)) {
            if has_flag(s, AFTER_SOFT_BREAK) { set_flag(s, MATCHING, false); }
            break;
        }
        s.matched += 1;
    }
    let is_any = s.matched > first;
    if !is_any {
        if has_flag(s, AFTER_SOFT_BREAK) || count == 0 { return false; }
        close_last(s);
    }
    if is_all_matched(s) { set_flag(s, MATCHING, false); }
    found(l, if is_any { BLOCK_CONTINUATION } else { BLOCK_CLOSE })
}

// ---- lists and breaks ----------------------------------------------------

// Opens a list item after its marker and the blanks behind it, whose width is
// not zero. `digits` is the width of a marker beyond one column.
fn found_item(s: State&, l: sitter::Lexer&, token: i64, blanks: i64, digits: i64 = 0) -> bool {
    let before = s.indentation;
    // One column belongs to the marker. More than four start with a code block.
    let is_code = blanks > 4;
    s.indentation = if is_code { blanks-1 } else { 0 };
    let width = if is_code { before } else { (before+blanks-1) & 0xff };
    found_block(s, l, token, LIST_ITEM+width+digits)
}

// An item without text does not end a paragraph.
fn item_token(s: const State&, token: i64, is_empty: bool) -> i64 {
    if is_empty && is_all_matched(s) { token+DONT_INTERRUPT } else { token }
}

// The marks of a list item or a break, which can have blanks between them.
struct Marks {
    count: i64,
    blanks: i64,            // width of those after the first mark
    is_spaced: bool,        // whether a mark comes after blanks
}

fn read_marks(s: State&, l: sitter::Lexer&, mark: i64) -> Marks {
    advance(s, l);
    var marks = Marks { count: 1, blanks: read_blanks(s, l), is_spaced: false };
    // The marker of a list item ends here.
    mark_end(s, l);
    var is_after_blank = marks.blanks > 0;
    while l.lookahead == mark || is_blank(l.lookahead) {
        if l.lookahead == mark { marks.count += 1; marks.is_spaced = is_after_blank; } else { is_after_blank = true; }
        advance(s, l);
    }
    marks
}

// A break, a list item or both. Then it is a break.
fn scan_star(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let marks = read_marks(s, l, '*');
    let is_full = is_line_end(l.lookahead);
    if marks.count >= 3 && is_full && valid[THEMATIC_BREAK] != 0 && s.indentation < 4 { return found_line(s, l, THEMATIC_BREAK); }
    let is_empty = marks.count == 1 && is_full;
    let token = item_token(s, LIST_MARKER_STAR, is_empty);
    let blanks = if is_empty { 1 } else { marks.blanks };
    blanks > 0 && valid[token] != 0 && found_item(s, l, token, blanks)
}

fn scan_underscore(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let marks = read_marks(s, l, '_');
    marks.count >= 3 && is_line_end(l.lookahead) && valid[THEMATIC_BREAK] != 0 && found_line(s, l, THEMATIC_BREAK)
}

// A heading above, a break, a list item or metadata.
fn scan_minus(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let wants_item = valid[LIST_MARKER_MINUS] != 0 || valid[LIST_MARKER_MINUS+DONT_INTERRUPT] != 0;
    let wants_line = valid[SETEXT_H2_UNDERLINE] != 0 || valid[THEMATIC_BREAK] != 0 || valid[MINUS_METADATA] != 0;
    if s.indentation > 3 || !(wants_item || wants_line) { return false; }
    let marks = read_marks(s, l, '-');
    let is_full = is_line_end(l.lookahead);
    let is_empty = marks.count == 1 && is_full;
    let token = item_token(s, LIST_MARKER_MINUS, is_empty);
    let blanks = if is_empty { 1 } else { marks.blanks };
    var is_line = true;
    if is_full && !marks.is_spaced && valid[SETEXT_H2_UNDERLINE] != 0 && is_all_matched(s) { found_line(s, l, SETEXT_H2_UNDERLINE); }
    else if is_full && marks.count >= 3 && valid[THEMATIC_BREAK] != 0 { found_line(s, l, THEMATIC_BREAK); }
    else if blanks > 0 && valid[token] != 0 { return found_item(s, l, token, blanks); }
    else { is_line = false; }
    // Metadata takes precedence if it has an end.
    let is_metadata = is_full && marks.count == 3 && !marks.is_spaced && valid[MINUS_METADATA] != 0;
    (is_metadata && scan_metadata(s, l, '-', MINUS_METADATA)) || is_line
}

fn scan_plus(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let wants_item = valid[LIST_MARKER_PLUS] != 0 || valid[LIST_MARKER_PLUS+DONT_INTERRUPT] != 0;
    let wants_metadata = valid[PLUS_METADATA] != 0;
    if s.indentation > 3 || !(wants_item || wants_metadata) { return false; }
    advance(s, l);
    if wants_metadata && l.lookahead == '+' {
        if !read_word(s, l, "++") { return false; }
        read_blanks(s, l);
        return is_line_end(l.lookahead) && scan_metadata(s, l, '+', PLUS_METADATA);
    }
    let blanks = read_blanks(s, l);
    let is_empty = is_line_end(l.lookahead);
    let token = item_token(s, LIST_MARKER_PLUS, is_empty);
    (is_empty || blanks > 0) && valid[token] != 0 && found_item(s, l, token, if is_empty { 1 } else { blanks })
}

// The lines up to one with three marks, from the end of the first one on.
fn scan_metadata(s: State&, l: sitter::Lexer&, mark: i64, token: i64) -> bool {
    loop {
        read_line_end(s, l);
        if read_run(s, l, mark) == 3 {
            read_blanks(s, l);
            if is_line_end(l.lookahead) {
                read_line_end(s, l);
                mark_end(s, l);
                return found(l, token);
            }
        }
        read_line(s, l);
        if sitter::eof(l) { return false; }
    }
}

fn scan_number(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let wants_dot = valid[LIST_MARKER_DOT] != 0 || valid[LIST_MARKER_DOT+DONT_INTERRUPT] != 0;
    let wants_parenthesis = valid[LIST_MARKER_PARENTHESIS] != 0 || valid[LIST_MARKER_PARENTHESIS+DONT_INTERRUPT] != 0;
    if s.indentation > 3 || !(wants_dot || wants_parenthesis) { return false; }
    var digits = 0;
    while is_digit(l.lookahead) { digits += 1; advance(s, l); }
    if digits > 9 || (l.lookahead != '.' && l.lookahead != ')') { return false; }
    let token = if l.lookahead == '.' { LIST_MARKER_DOT } else { LIST_MARKER_PARENTHESIS };
    advance(s, l);
    let blanks = read_blanks(s, l);
    let is_empty = is_line_end(l.lookahead);
    // An item only ends a paragraph if its number has one digit. This does not
    // show in the token.
    if !(is_empty || blanks > 0) || valid[item_token(s, token, is_empty || digits > 1)] == 0 { return false; }
    found_item(s, l, token, if is_empty { 1 } else { blanks }, digits)
}

// ---- code, quotes and headings -------------------------------------------

fn scan_fence(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let mark = l.lookahead;
    let is_tilde = mark == '~';
    let level = read_run(s, l, mark) & 0xff;
    mark_end(s, l);
    let end = if is_tilde { FENCE_END_TILDE } else { FENCE_END_BACKTICK };
    if valid[end] != 0 && s.indentation < 4 && level >= s.fence {
        read_blanks(s, l);
        if is_line_end(l.lookahead) { s.fence = 0; return found(l, end); }
    }
    let start = if is_tilde { FENCE_START_TILDE } else { FENCE_START_BACKTICK };
    if valid[start] == 0 || level < 3 { return false; }
    // A backtick behind it makes this a code span.
    while !is_tilde && !is_line_end(l.lookahead) && !sitter::eof(l) {
        if l.lookahead == mark { return false; }
        advance(s, l);
    }
    s.fence = level;
    s.indentation = 0;
    found_block(s, l, start, FENCED_CODE)
}

fn scan_quote(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if valid[BLOCK_QUOTE_START] == 0 { return false; }
    read_quote_mark(s, l);
    found_block(s, l, BLOCK_QUOTE_START, BLOCK_QUOTE)
}

fn scan_heading(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if valid[ATX_H1_MARKER] == 0 || s.indentation > 3 { return false; }
    var level = 0;
    while l.lookahead == '#' && level <= 6 { level += 1; advance(s, l); }
    level <= 6 && (is_blank(l.lookahead) || is_line_end(l.lookahead)) && found_line(s, l, ATX_H1_MARKER+level-1)
}

fn scan_underline(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if valid[SETEXT_H1_UNDERLINE] == 0 || !is_all_matched(s) { return false; }
    read_run(s, l, '=');
    read_blanks(s, l);
    if !is_line_end(l.lookahead) { return false; }
    mark_end(s, l);
    found(l, SETEXT_H1_UNDERLINE)
}

// ---- HTML blocks ---------------------------------------------------------

fn is_listed(names: const u8[:], name: const u8[:]) -> bool {
    for known in split(names, ' ') { if known == name { return true; } }
    false
}

// Which block starts with <! and these characters, or ERROR. The last of them
// is still the next one.
fn scan_declaration(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> i64 {
    let ch: i64 = l.lookahead;
    if ch == '-' { return if read_word(s, l, "-") && l.lookahead == '-' && valid[HTML_BLOCK_2_START] != 0 { HTML_BLOCK_2_START } else { ERROR }; }
    if ch >= 'A' && ch <= 'Z' && valid[HTML_BLOCK_4_START] != 0 { return HTML_BLOCK_4_START; }
    if ch == '[' && read_word(s, l, "[CDATA") && l.lookahead == '[' && valid[HTML_BLOCK_5_START] != 0 { return HTML_BLOCK_5_START; }
    ERROR
}

// Leaves the start of the name in lower case. Returns its whole length.
fn read_tag_name(s: State&, l: sitter::Lexer&, name: u8[>..]&) -> i64 {
    var size = 0;
    while is_letter(l.lookahead) {
        if size < MOST_NAME { name.push((l.lookahead | 0x20) as! u8); }
        size += 1;
        advance(s, l);
    }
    size
}

fn scan_html(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if !contains(valid[HTML_BLOCK_1_START..CLOSE_BLOCK], 1) { return false; }
    advance(s, l);
    if l.lookahead == '?' && valid[HTML_BLOCK_3_START] != 0 { return found_next(s, l, HTML_BLOCK_3_START); }
    if l.lookahead == '!' {
        advance(s, l);
        let token = scan_declaration(s, l, valid);
        if token != ERROR { return found_next(s, l, token); }
    }
    scan_tag(s, l, valid)
}

// An HTML block that starts with the next character as the last of its token.
fn found_next(s: State&, l: sitter::Lexer&, token: i64) -> bool {
    advance(s, l);
    found_block(s, l, token, ANONYMOUS)
}

fn scan_tag(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let is_closing = l.lookahead == '/';
    if is_closing { advance(s, l); }
    var name: u8[>..] = [];
    let size = read_tag_name(s, l, name);
    if size == 0 { return false; }
    var is_finished = false;
    if size <= MOST_NAME {
        let is_whole = is_blank(l.lookahead) || is_line_end(l.lookahead) || l.lookahead == '>';
        let raw = if is_closing { HTML_BLOCK_1_END } else { HTML_BLOCK_1_START };
        if is_whole && valid[raw] != 0 && is_listed(RAW_NAMES, name) {
            return if is_closing { found(l, raw) } else { found_block(s, l, raw, ANONYMOUS) };
        }
        if l.lookahead == '/' {
            advance(s, l);
            is_finished = l.lookahead == '>';
            if is_finished { advance(s, l); }
        }
        if (is_whole || is_finished) && valid[HTML_BLOCK_6_START] != 0 && is_listed(BLOCK_NAMES, name) {
            return found_block(s, l, HTML_BLOCK_6_START, ANONYMOUS);
        }
    }
    // Any other tag has to be alone in its line.
    if valid[HTML_BLOCK_7_START] == 0 || !(is_finished || read_tag(s, l, is_closing)) { return false; }
    read_blanks(s, l);
    is_line_end(l.lookahead) && found_block(s, l, HTML_BLOCK_7_START, ANONYMOUS)
}

// The rest of a tag after the letters of its name.
fn read_tag(s: State&, l: sitter::Lexer&, is_closing: bool) -> bool {
    while is_alphanumeric(l.lookahead) || l.lookahead == '-' { advance(s, l); }
    if is_closing { read_blanks(s, l); }
    else if !read_attributes(s, l) { return false; }
    read_word(s, l, ">")
}

fn read_attributes(s: State&, l: sitter::Lexer&) -> bool {
    var is_spaced = false;
    loop {
        if is_blank(l.lookahead) { is_spaced = true; read_blanks(s, l); }
        if l.lookahead == '/' { advance(s, l); return true; }
        if l.lookahead == '>' { return true; }
        if !is_spaced || !(is_letter(l.lookahead) || l.lookahead == '_' || l.lookahead == ':') { return false; }
        advance(s, l);
        while is_attribute(l.lookahead) { advance(s, l); }
        is_spaced = is_blank(l.lookahead);
        read_blanks(s, l);
        if l.lookahead == '=' {
            advance(s, l);
            is_spaced = false;
            read_blanks(s, l);
            if !read_value(s, l) { return false; }
        }
    }
}

fn is_attribute(ch: i64) -> bool { is_alphanumeric(ch) || ch == '_' || ch == '.' || ch == ':' || ch == '-' }

fn read_value(s: State&, l: sitter::Lexer&) -> bool {
    let quote = l.lookahead;
    if quote == '\'' || quote == '"' {
        advance(s, l);
        while l.lookahead != quote && !is_line_end(l.lookahead) && !sitter::eof(l) { advance(s, l); }
        if l.lookahead != quote { return false; }
        advance(s, l);
        return true;
    }
    var is_any = false;
    while !ends_value(l.lookahead) && !sitter::eof(l) { is_any = true; advance(s, l); }
    is_any
}

fn ends_value(ch: i64) -> bool {
    match ch { '"', '\'', '=', '<', '>', '`' => true, _ => is_blank(ch) || is_line_end(ch) }
}

// ---- tables --------------------------------------------------------------

// Returns the number of cells in a header or -1 if it has neither a pipe
// between two cells nor one on both sides.
fn read_header(s: State&, l: sitter::Lexer&) -> i64 {
    let starts = l.lookahead == '|';
    var ends = false;
    var cells = 0;
    if starts { advance(s, l); }
    while !is_line_end(l.lookahead) && !sitter::eof(l) {
        let ch = l.lookahead;
        if ch == '|' { cells += 1; ends = true; } else if !is_blank(ch) { ends = false; }
        advance(s, l);
        if ch == '\\' && is_punctuation(l.lookahead) { advance(s, l); }
    }
    if cells == 0 && !(starts && ends) { return -1; }
    if ends { cells } else { cells+1 }
}

// Returns the number of cells in the line below a header or -1.
fn read_delimiters(s: State&, l: sitter::Lexer&) -> i64 {
    var cells = 0;
    if l.lookahead == '|' { advance(s, l); }
    loop {
        read_blanks(s, l);
        if l.lookahead != '|' {
            let is_aligned = l.lookahead == ':';
            if is_aligned { advance(s, l); }
            let has_line = read_run(s, l, '-') > 0;
            if (is_aligned || l.lookahead == ':') && !has_line { return -1; }
            if l.lookahead == ':' { advance(s, l); }
            read_blanks(s, l);
            if l.lookahead != '|' {
                if !is_line_end(l.lookahead) { return -1; }
                return if has_line { cells+1 } else { cells };
            }
        }
        cells += 1;
        advance(s, l);
    }
}

// The start of a table, which has no width. The delimiters follow in the next
// line of the same blocks.
fn scan_table(s: State&, l: sitter::Lexer&) -> bool {
    mark_end(s, l);
    let cells = read_header(s, l);
    if cells < 0 || !is_line_end(l.lookahead) { return false; }
    start_line(s, l);
    s.is_trying = true;
    for i in block_count(s) { if !match_block(s, l, block_at(s, i)) { return false; } }
    read_delimiters(s, l) == cells && found(l, PIPE_TABLE_START)
}

// ---- lines ---------------------------------------------------------------

fn clear_indentation(s: State&) { s.indentation = 0; s.column = 0; }

// Goes to the first character of the next line that is not blank.
fn start_line(s: State&, l: sitter::Lexer&) {
    read_line_end(s, l);
    clear_indentation(s);
    read_indentation(s, l);
}

// Whether the next line of a paragraph goes on with the open blocks and, if
// so, whether it then starts another block.
fn is_interrupted(s: State&, l: sitter::Lexer&) -> bool {
    if has_flag(s, MATCHING) { return match_blocks(s, l); }
    read_indentation(s, l);
    is_line_end(l.lookahead) || scan_start(s, l, INTERRUPTS)
}

fn scan_soft_line_end(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    sitter::mark_end(l);
    read_indentation(s, l);
    s.is_trying = true;
    let before = s.matched;
    s.matched = 0;
    while s.matched < block_count(s) && match_block(s, l, block_at(s, s.matched)) { s.matched += 1; }
    let is_any = s.matched > 0;
    let is_all = is_all_matched(s);
    let goes_on = !sitter::eof(l) && !is_interrupted(s, l);
    s.matched = if goes_on { 0 } else { before };
    clear_indentation(s);
    if !goes_on { return false; }
    set_flag(s, MATCHING, is_any);
    if valid[PIPE_TABLE_LINE_ENDING] != 0 { return is_all && found(l, PIPE_TABLE_LINE_ENDING); }
    set_flag(s, AFTER_SOFT_BREAK, true);
    found(l, SOFT_LINE_ENDING)
}

fn scan_line_end(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let wants_soft = valid[SOFT_LINE_ENDING] != 0 || valid[PIPE_TABLE_LINE_ENDING] != 0;
    if !wants_soft && valid[LINE_ENDING] == 0 { return false; }
    read_line_end(s, l);
    clear_indentation(s);
    if wants_soft && !has_flag(s, CLOSING) && scan_soft_line_end(s, l, valid) { return true; }
    if valid[LINE_ENDING] == 0 { return false; }
    s.matched = 0;
    set_flag(s, MATCHING, block_count(s) > 0);
    set_flag(s, AFTER_SOFT_BREAK, false);
    found(l, LINE_ENDING)
}

// What starts with the next character, which ends no line.
fn scan_start(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if s.indentation >= 4 && valid[INDENTED_CHUNK_START] != 0 && valid[NO_INDENTED_CHUNK] == 0 {
        s.indentation -= 4;
        return found_block(s, l, INDENTED_CHUNK_START, INDENTED_CODE);
    }
    match l.lookahead {
        '`', '~' => scan_fence(s, l, valid),
        '*' => scan_star(s, l, valid),
        '_' => scan_underscore(s, l, valid),
        '>' => scan_quote(s, l, valid),
        '#' => scan_heading(s, l, valid),
        '=' => scan_underline(s, l, valid),
        '+' => scan_plus(s, l, valid),
        '0'..':' => scan_number(s, l, valid),
        '-' => scan_minus(s, l, valid),
        '<' => scan_html(s, l, valid),
        _ => valid[PIPE_TABLE_START] != 0 && scan_table(s, l),
    }
}

fn scan_end(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    if valid[TOKEN_EOF] != 0 { return found(l, TOKEN_EOF); }
    if block_count(s) == 0 { return false; }
    close_last(s);
    found(l, BLOCK_CLOSE)
}

fn scan(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    s.is_trying = false;
    if valid[TRIGGER_ERROR] != 0 { return found(l, ERROR); }
    if valid[CLOSE_BLOCK] != 0 { set_flag(s, CLOSING, true); return found(l, CLOSE_BLOCK); }
    if sitter::eof(l) { return scan_end(s, l, valid); }
    if has_flag(s, MATCHING) {
        if match_blocks(s, l) { return true; }
    } else {
        read_indentation(s, l);
        if !is_line_end(l.lookahead) { return scan_start(s, l, valid); }
        if valid[BLANK_LINE_START] != 0 { return found(l, BLANK_LINE_START); }
    }
    is_line_end(l.lookahead) && scan_line_end(s, l, valid)
}
