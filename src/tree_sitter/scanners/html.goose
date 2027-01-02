// The external scanner of tree-sitter-html, from its scanner.c and tag.h, see
// LICENSE-tree-sitter-html.
//
// It keeps the names of all open elements. C writes them to the state of
// nearly every token and reads them back for the next one. Here they are kept
// the way they are saved, so that both take the time of a copy, and the next
// token can go on from what is there.
namespace html_scanner;
import std;
import tree_sitter.lexer;
import tree_sitter.opcodes;

// Tokens, in the order of the grammar.
const START_TAG_NAME = 0;
const SCRIPT_START_TAG_NAME = 1;
const STYLE_START_TAG_NAME = 2;
const END_TAG_NAME = 3;
const ERRONEOUS_END_TAG_NAME = 4;
const SELF_CLOSING_TAG_DELIMITER = 5;
const IMPLICIT_END_TAG = 6;
const RAW_TEXT = 7;
const COMMENT = 8;

// The kind of an element is its place in this list. The first ones never have
// an end tag. END_OF_VOID_TAGS and UNKNOWN are no names.
let NAMES: const u8[:] = "AREA BASE BASEFONT BGSOUND BR COL COMMAND EMBED FRAME HR IMAGE IMG INPUT ISINDEX KEYGEN LINK MENUITEM META NEXTID PARAM SOURCE TRACK WBR END_OF_VOID_TAGS A ABBR ADDRESS ARTICLE ASIDE AUDIO B BDI BDO BLOCKQUOTE BODY BUTTON CANVAS CAPTION CITE CODE COLGROUP DATA DATALIST DD DEL DETAILS DFN DIALOG DIV DL DT EM FIELDSET FIGCAPTION FIGURE FOOTER FORM H1 H2 H3 H4 H5 H6 HEAD HEADER HGROUP HTML I IFRAME INS KBD LABEL LEGEND LI MAIN MAP MARK MATH MENU METER NAV NOSCRIPT OBJECT OL OPTGROUP OPTION OUTPUT P PICTURE PRE PROGRESS Q RB RP RT RTC RUBY S SAMP SCRIPT SECTION SELECT SLOT SMALL SPAN STRONG STYLE SUB SUMMARY SUP SVG TABLE TBODY TD TEMPLATE TEXTAREA TFOOT TH THEAD TIME TITLE TR U UL VAR VIDEO";
const COL = 5;
const HR = 9;
const END_OF_VOID_TAGS = 23;
const BODY = 34;
const COLGROUP = 40;
const DD = 43;
const DT = 50;
const HEAD = 63;
const HTML = 66;
const LI = 73;
const OPTGROUP = 84;
const P = 87;
const RB = 92;
const RP = 93;
const RT = 94;
const SCRIPT = 99;
const STYLE = 106;
const TD = 113;
const TH = 117;
const TR = 121;
const CUSTOM = 126;         // with a name of its own
const UNKNOWN = 127;        // one that did not fit in a saved state
let NOT_IN_PARAGRAPHS: u8[26] = [26, 27, 28, 33, 45, 48, 49, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 64, HR, 74, 80, 83, P, 89, 100];

// Where each of them starts there, and the kinds by the hash of their name.
let STARTS: u16[CUSTOM+1] = name_starts();
const SLOTS = 512;
const FREE = 255;
let KINDS: u8[SLOTS] = hashed_names();

const HEADER = 4;
const MOST_NAME = 255;
const MOST_TAGS = 0xffff;

root struct State {
    // The number of elements that fit in a state and that of all, 16 bits
    // each, and for each that fits its kind. A name and its length follow
    // the kind CUSTOM.
    saved: u8[>..] = [0, 0, 0, 0],
    kinds: u8[>..] = [],        // of the elements in `saved`
    ends: u16[>..] = [],        // where each of them ends there
    hidden: i64 = 0,            // elements after those
    // Whether saving and restoring the elements would change them.
    is_settled: bool = true,
    name: u8[>..] = [],         // that was just read, in capitals
}

// ---- names ---------------------------------------------------------------

fn name_starts() -> u16[CUSTOM+1] {
    var starts: u16[CUSTOM+1] = [0; CUSTOM+1];
    var at = 0;
    for name, kind in split(NAMES, ' ') {
        at += name.len+1;
        starts[kind+1] = at as! u16;
    }
    return starts;
}

fn slot_of(name: const u8[:]) -> i64 {
    var hash = name.len;
    for ch in name { hash = (hash*31+ch) & 0xffffff; }
    (hash ^ (hash >> 9)) & (SLOTS-1)
}

fn hashed_names() -> u8[SLOTS] {
    var table: u8[SLOTS] = [FREE; SLOTS];
    for name, kind in split(NAMES, ' ') {
        if kind == END_OF_VOID_TAGS { continue; }
        var slot = slot_of(name);
        while table[slot] != FREE { slot = (slot+1) & (SLOTS-1); }
        table[slot] = kind as! u8;
    }
    return table;
}

fn kind_of(name: const u8[:]) -> i64 {
    var slot = slot_of(name);
    while KINDS[slot] != FREE {
        let kind: i64 = KINDS[slot];
        if NAMES[STARTS[kind]..STARTS[kind+1]-1] == name { return kind; }
        slot = (slot+1) & (SLOTS-1);
    }
    CUSTOM
}

// ---- open elements -------------------------------------------------------

inline fn count_at(bytes: const u8[:], at: i64) -> i64 { bytes[at] | ((bytes[at+1] as i64) << 8) }

inline fn set_count(bytes: u8[:], at: i64, count: i64) {
    bytes[at] = count as! u8;
    bytes[at+1] = (count >> 8) as! u8;
}

fn is_empty(s: const State&) -> bool { s.kinds.len+s.hidden == 0 }

fn last_kind(s: const State&) -> i64 {
    if s.hidden > 0 { UNKNOWN } else if s.kinds.len > 0 { s.kinds[s.kinds.len-1] } else { -1 }
}

// The place of the last entry in `saved`.
fn last_entry(s: const State&) -> i64 { if s.ends.len > 1 { s.ends[s.ends.len-2] } else { HEADER } }

// Whether the last element has this kind and, if it is CUSTOM, this name.
fn is_last(s: const State&, kind: i64, name: const u8[:]) -> bool {
    if kind != last_kind(s) { return false; }
    kind != CUSTOM || s.saved[last_entry(s)+2..] == name
}

// A kind takes a byte of a state, which never gets full.
fn has_room(s: const State&) -> bool { s.saved.len+1 < code::BUFFER_SIZE }

fn push(s: State&, kind: i64, given: const u8[:]) {
    let name = given[..if kind == CUSTOM { min(given.len, MOST_NAME) } else { 0 }];
    let size = if kind == CUSTOM { 2+name.len } else { 1 };
    if s.hidden > 0 || s.saved.len+size >= code::BUFFER_SIZE {
        s.hidden += 1;
        s.is_settled = !has_room(s);
        return;
    }
    s.saved.push(kind as! u8);
    if kind == CUSTOM {
        s.saved.push(name.len as! u8);
        s.saved.append(name);
    }
    s.kinds.push(kind as! u8);
    s.ends.push(s.saved.len as! u16);
}

fn pop(s: State&) {
    if s.hidden > 0 { s.hidden -= 1; return; }
    s.saved.resize(last_entry(s), 0);
    s.ends.pop();
    s.kinds.pop();
}

// ---- state ---------------------------------------------------------------

fn create(s: State&) { restore(s, [0, 0, 0, 0]); }

fn serialize(s: State&, out: u8[:]) -> i64 {
    let count = s.kinds.len+s.hidden;
    if count > MOST_TAGS { s.is_settled = false; }
    set_count(s.saved, 0, s.kinds.len);
    set_count(s.saved, 2, min(count, MOST_TAGS));
    out[..s.saved.len].copy_from(s.saved);
    s.saved.len
}

fn deserialize(s: State&, bytes: const u8[:]) {
    if bytes.len < HEADER { if !is_empty(s) { create(s); } return; }
    if !s.is_settled || s.saved[..] != bytes { restore(s, bytes); }
}

// Elements that did not fit come back without a name, but take less room.
fn restore(s: State&, bytes: const u8[:]) {
    s.saved.clear();
    s.saved.append(bytes);
    s.kinds.clear();
    s.ends.clear();
    var at = HEADER;
    for _ in count_at(bytes, 0) {
        let kind = bytes[at];
        at += if kind == CUSTOM { 2+bytes[at+1] as i64 } else { 1 };
        s.kinds.push(kind);
        s.ends.push(at as! u16);
    }
    s.hidden = count_at(bytes, 2)-s.kinds.len;
    s.is_settled = true;
    while s.hidden > 0 && has_room(s) {
        s.hidden = s.hidden-1;
        s.saved.push(UNKNOWN);
        s.kinds.push(UNKNOWN);
        s.ends.push(s.saved.len as! u16);
    }
}

// ---- tokens --------------------------------------------------------------

inline fn advance(l: sitter::Lexer&) { sitter::advance(l, false); }

fn found(l: sitter::Lexer&, token: i64) -> bool {
    l.result_symbol = token;
    true
}

inline fn is_name(ch: i64) -> bool { code::classes(ch) & code::CLASS_BITS[0] != 0 || ch == '-' || ch == ':' }

// Leaves the name in s.name.
fn read_name(s: State&, l: sitter::Lexer&) {
    s.name.clear();
    while is_name(l.lookahead) {
        let ch: i64 = l.lookahead;
        s.name.push((if ch >= 'a' && ch <= 'z' { ch-32 } else { ch }) as! u8);
        advance(l);
    }
}

fn scan_comment(l: sitter::Lexer&) -> bool {
    for _ in 2 {
        if l.lookahead != '-' { return false; }
        advance(l);
    }
    var dashes = 0;
    while l.lookahead != 0 {
        if l.lookahead == '>' && dashes >= 2 {
            advance(l);
            sitter::mark_end(l);
            return found(l, COMMENT);
        }
        dashes = if l.lookahead == '-' { dashes+1 } else { 0 };
        advance(l);
    }
    false
}

// The text of a script or a style, up to its end tag.
fn scan_raw_text(s: const State&, l: sitter::Lexer&) -> bool {
    if is_empty(s) { return false; }
    sitter::mark_end(l);
    let delimiter: const u8[:] = if last_kind(s) == SCRIPT { "</SCRIPT" } else { "</STYLE" };
    var matched = 0;
    while l.lookahead != 0 {
        let ch: i64 = l.lookahead;
        if (if ch >= 'a' && ch <= 'z' { ch-32 } else { ch }) == delimiter[matched] {
            matched += 1;
            if matched == delimiter.len { break; }
            advance(l);
        } else {
            matched = 0;
            advance(l);
            sitter::mark_end(l);
        }
    }
    found(l, RAW_TEXT)
}

// Whether an element of this kind may have a child of that one. If not, the
// child ends it.
fn can_contain(kind: i64, child: i64) -> bool {
    match kind {
        LI => child != LI,
        DT, DD => child != DT && child != DD,
        P => !contains(NOT_IN_PARAGRAPHS, child as! u8),
        COLGROUP => child == COL,
        RB, RT, RP => child != RB && child != RT && child != RP,
        OPTGROUP => child != OPTGROUP,
        TR => child != TR,
        TD, TH => child != TD && child != TH && child != TR,
        _ => true,
    }
}

fn end_last(s: State&, l: sitter::Lexer&) -> bool {
    pop(s);
    found(l, IMPLICIT_END_TAG)
}

fn scan_implicit_end_tag(s: State&, l: sitter::Lexer&) -> bool {
    let parent = last_kind(s);
    let is_closing = l.lookahead == '/';
    if is_closing { advance(l); }
    else if parent >= 0 && parent < END_OF_VOID_TAGS { return end_last(s, l); }
    read_name(s, l);
    if s.name.len == 0 && !sitter::eof(l) { return false; }
    let next = kind_of(s.name);
    if is_closing {
        // An end tag that fits closes the last element. One that fits another
        // closes all up to it, one by one.
        if is_last(s, next, s.name) || !contains(s.kinds[..], next as! u8) { return false; }
        return end_last(s, l);
    }
    let is_root = parent == HTML || parent == HEAD || parent == BODY;
    if parent < 0 || (can_contain(parent, next) && !(is_root && sitter::eof(l))) { return false; }
    end_last(s, l)
}

fn scan_start_tag_name(s: State&, l: sitter::Lexer&) -> bool {
    read_name(s, l);
    if s.name.len == 0 { return false; }
    let kind = kind_of(s.name);
    push(s, kind, s.name);
    found(l, if kind == SCRIPT { SCRIPT_START_TAG_NAME } else if kind == STYLE { STYLE_START_TAG_NAME } else { START_TAG_NAME })
}

fn scan_end_tag_name(s: State&, l: sitter::Lexer&) -> bool {
    read_name(s, l);
    if s.name.len == 0 { return false; }
    if !is_last(s, kind_of(s.name), s.name) { return found(l, ERRONEOUS_END_TAG_NAME); }
    pop(s);
    found(l, END_TAG_NAME)
}

fn scan_self_closing_tag_delimiter(s: State&, l: sitter::Lexer&) -> bool {
    advance(l);
    if l.lookahead != '>' { return false; }
    advance(l);
    if !is_empty(s) {
        pop(s);
        l.result_symbol = SELF_CLOSING_TAG_DELIMITER;
    }
    true
}

fn scan(s: State&, l: sitter::Lexer&, valid: const u8[:]) -> bool {
    let wants_start = valid[START_TAG_NAME] != 0;
    let wants_name = wants_start || valid[END_TAG_NAME] != 0;
    let wants_text = valid[RAW_TEXT] != 0;
    if wants_text && !wants_name { return scan_raw_text(s, l); }
    while l.lookahead == ' ' || (l.lookahead >= 9 && l.lookahead <= 13) { sitter::advance(l, true); }
    match l.lookahead {
        '<' => {
            sitter::mark_end(l);
            advance(l);
            if l.lookahead == '!' {
                advance(l);
                return scan_comment(l);
            }
            return valid[IMPLICIT_END_TAG] != 0 && scan_implicit_end_tag(s, l);
        },
        0 => { return valid[IMPLICIT_END_TAG] != 0 && scan_implicit_end_tag(s, l); },
        '/' => { return valid[SELF_CLOSING_TAG_DELIMITER] != 0 && scan_self_closing_tag_delimiter(s, l); },
        _ => {},
    }
    if !wants_name || wants_text { return false; }
    if wants_start { scan_start_tag_name(s, l) } else { scan_end_tag_name(s, l) }
}
