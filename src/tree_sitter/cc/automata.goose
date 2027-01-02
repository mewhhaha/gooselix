// Compiles ts_lex and ts_lex_keywords. Each state of a generated lexer is
// an ordered list of tests on the lookahead character, so it reduces to a
// map from characters to moves:
//
//   lex_code[lex_state_at[s]]       accepted symbol | character set << 16
//   lex_code[lex_state_at[s]+1+k]   move for class k: target state, with
//                                   LEX_SKIP, or LEX_NONE
//   lex_columns[set*130+c]          class of an ASCII character c, of the
//                                   end of input (128), of a bad byte (129)
//   lex_wide_*                      classes of other characters, in ranges
//
// Classes are numbered by first use. States that divide the characters in
// the same way share a set whatever their moves are.
namespace generated;
import std;
import tree_sitter.language;
import tree_sitter.cc.source;

const EOF_COLUMN = 128;
const BAD_COLUMN = 129;
const LAST = 0x110000;      // one past the last character

// A set of lookahead values is a sorted list of the positions where
// membership changes, starting outside the set. Position zero stands for
// the invalid character -1 and position c+1 for character c. The end of
// input reads as character zero with `eof` set, so it needs its own flag.
struct Set { first: i64 = 0, past: i64 = 0, eof: bool = false }

struct Piece { start: u32, move: u32 }

struct Row { at: i64, len: i64 }

root struct Automata {
    // Sets under evaluation form a stack in `edges`. Named character sets
    // stay in `named`.
    edges: u32[>..<] = [],
    named_edges: u32[>..] = [],
    named: Set[>..] = [],
    pieces: Piece[>..] = [],
    scratch: Piece[>..] = [],
    moves: u32[>..] = [],
    classes: u8[>..] = [],
    wide_start: u32[>..] = [],
    wide_class: u16[>..] = [],
    // Hash tables of finished character sets and states.
    sets: i32[>..] = [],
    row_slots: i32[>..] = [],
    rows: Row[>..] = [],
}

// ---- set expressions -----------------------------------------------------

fn interval(auto: Automata&, lo: i64, hi: i64) -> Set {
    // Characters lo to hi-1, where -1 is the smallest.
    let first = auto.edges.len;
    let from = max(lo+1, 0);
    let to = min(hi+1, LAST+1);
    if from < to {
        auto.edges.push(from as u32);
        auto.edges.push(to as u32);
    }
    Set { first: first, past: auto.edges.len, eof: lo <= 0 && hi > 0 }
}

fn complement(auto: Automata&, set: Set) -> Set {
    // Prefix the start and drop it again if it was there already.
    if set.past > set.first && auto.edges[set.first] == 0 {
        for i in set.first..set.past-1 { auto.edges[i] = auto.edges[i+1]; }
        let _ = auto.edges.pop();
    } else {
        auto.edges.push(0);
        var i = auto.edges.len-1;
        while i > set.first { auto.edges[i] = auto.edges[i-1]; i -= 1; }
        auto.edges[set.first] = 0;
    }
    // Close the list at the end of the character range.
    if auto.edges.len > set.first && auto.edges[auto.edges.len-1] == LAST+1 { let _ = auto.edges.pop(); }
    else { auto.edges.push(LAST+1); }
    Set { first: set.first, past: auto.edges.len, eof: !set.eof }
}

// Both operands are on top of the stack, a below b. The result replaces
// them.
fn combine(auto: Automata&, a: Set, b: Set, both: bool) -> Set {
    var i = a.first;
    var j = b.first;
    var in_a = false;
    var in_b = false;
    var inside = false;
    while i < a.past || j < b.past {
        let next = if j == b.past || (i < a.past && auto.edges[i] <= auto.edges[j]) { auto.edges[i] }
            else { auto.edges[j] };
        if i < a.past && auto.edges[i] == next { in_a = !in_a; i += 1; }
        if j < b.past && auto.edges[j] == next { in_b = !in_b; j += 1; }
        let now = if both { in_a && in_b } else { in_a || in_b };
        if now != inside { auto.edges.push(next); inside = now; }
    }
    let count = auto.edges.len-b.past;
    for k in count { auto.edges[a.first+k] = auto.edges[b.past+k]; }
    auto.edges.resize(a.first+count, 0);
    Set { first: a.first, past: a.first+count, eof: if both { a.eof && b.eof } else { a.eof || b.eof } }
}

fn copy_set(auto: Automata&, first: i64, past: i64, eof: bool) -> Set {
    let at = auto.edges.len;
    for i in first..past { let edge = auto.edges[i]; auto.edges.push(edge); }
    Set { first: at, past: auto.edges.len, eof: eof }
}

fn named_set(src: Source&, auto: Automata&, name: const u8[:]) -> Set {
    let found = find_name(src, name);
    guard found else { fail(src, "undefined character set"); return Set {}; }
    if found.kind != Kind.CharacterSet { fail(src, "expected a character set"); }
    let set = auto.named[found.value];
    let first = auto.edges.len;
    for edge in auto.named_edges[set.first..set.past] { auto.edges.push(edge); }
    Set { first: first, past: auto.edges.len, eof: set.eof }
}

fn save_set(src: Source&, auto: Automata&, set: Set, at: i64, len: i64) {
    let first = auto.named_edges.len;
    auto.named_edges.append(auto.edges[set.first..set.past]);
    define_at(src, at, len, Kind.CharacterSet, auto.named.len);
    auto.named.push(Set { first: first, past: auto.named_edges.len, eof: set.eof });
    auto.edges.clear();
}

recursive fn condition(src: Source&, auto: Automata&) -> Set {
    var test = disjunction(src, auto);
    if !accept(src, '?') { return test; }
    // t ? a : b is (t && a) || (!t && b).
    let copy = copy_set(auto, test.first, test.past, test.eof);
    let yes = combine(auto, copy, condition(src, auto), true);
    expect(src, ':');
    // The three sets are test, yes, no. Evaluate no with its own copy of
    // the test, then drop the original below them.
    let again = copy_set(auto, test.first, test.past, test.eof);
    let other = complement(auto, again);
    let no = combine(auto, other, condition(src, auto), true);
    let result = combine(auto, yes, no, false);
    let count = result.past-result.first;
    for i in count { auto.edges[test.first+i] = auto.edges[result.first+i]; }
    auto.edges.resize(test.first+count, 0);
    Set { first: test.first, past: test.first+count, eof: result.eof }
}

recursive fn disjunction(src: Source&, auto: Automata&) -> Set {
    var set = conjunction(src, auto);
    while accept_text(src, "||") { set = combine(auto, set, conjunction(src, auto), false); }
    set
}

recursive fn conjunction(src: Source&, auto: Automata&) -> Set {
    var set = test(src, auto);
    while accept_text(src, "&&") { set = combine(auto, set, test(src, auto), true); }
    set
}

fn is_lookahead(name: const u8[:]) -> bool { name == "lookahead" || name == "c" }

recursive fn test(src: Source&, auto: Automata&) -> Set {
    if accept(src, '!') { return complement(auto, test(src, auto)); }
    if accept(src, '(') {
        let set = condition(src, auto);
        expect(src, ')');
        return set;
    }
    if at_word(src) {
        let mark = src.at;
        let name = word(src);
        if is_lookahead(name) {
            let op = comparison(src);
            return compare(auto, op, value(src));
        }
        if name == "eof" { return Set { first: auto.edges.len, past: auto.edges.len, eof: true }; }
        if name == "set_contains" {
            expect(src, '(');
            let set = named_set(src, auto, word(src));
            expect(src, ',');
            let _ = value(src);
            expect(src, ',');
            expect_word(src, "lookahead");
            expect(src, ')');
            return set;
        }
        if peek(src) == '(' {
            src.at += 1;
            if !is_lookahead(word(src)) { fail(src, "expected the lookahead character"); }
            expect(src, ')');
            return named_set(src, auto, name);
        }
        src.at = mark;
    }
    // 'a' <= lookahead
    let left = value(src);
    let op = comparison(src);
    if !is_lookahead(word(src)) { fail(src, "expected the lookahead character"); }
    compare(auto, match op {
        Less => Comparison.Greater,
        LessEqual => Comparison.GreaterEqual,
        Greater => Comparison.Less,
        GreaterEqual => Comparison.LessEqual,
        _ => op,
    }, left)
}

enum Comparison { Equal, Different, Less, LessEqual, Greater, GreaterEqual }

fn comparison(src: Source&) -> Comparison {
    if accept_text(src, "==") { return Comparison.Equal; }
    if accept_text(src, "!=") { return Comparison.Different; }
    if accept_text(src, "<=") { return Comparison.LessEqual; }
    if accept_text(src, ">=") { return Comparison.GreaterEqual; }
    if accept_text(src, "<") { return Comparison.Less; }
    if !accept_text(src, ">") { fail(src, "expected a comparison"); }
    Comparison.Greater
}

fn compare(auto: Automata&, op: Comparison, with: i64) -> Set {
    match op {
        Equal => interval(auto, with, with+1),
        Different => complement(auto, interval(auto, with, with+1)),
        Less => interval(auto, -1, with),
        LessEqual => interval(auto, -1, with+1),
        Greater => interval(auto, with+1, LAST),
        GreaterEqual => interval(auto, with, LAST),
    }
}

// static inline bool sym_x_character_set_1(int32_t c) { return ...; }
fn character_function(src: Source&, auto: Automata&, at: i64, len: i64) {
    save_set(src, auto, condition(src, auto), at, len);
    expect(src, ';');
    expect(src, '}');
}

// static const TSCharacterRange sym_x_character_set_1[] = {{'0', '9'}, ...};
fn character_table(src: Source&, auto: Automata&, at: i64, len: i64) {
    auto.edges.clear();
    var set = Set {};
    each_item(src) { _ =>
        expect(src, '{');
        let lo = value(src);
        expect(src, ',');
        let hi = value(src);
        expect(src, '}');
        // set_contains searches sorted ranges.
        if auto.edges.len > 0 && lo+1 < auto.edges[auto.edges.len-1] { fail(src, "unsorted character set"); }
        if auto.edges.len > 0 && lo+1 == auto.edges[auto.edges.len-1] {
            auto.edges[auto.edges.len-1] = (hi+2) as u32;
        } else {
            auto.edges.push((lo+1) as u32);
            auto.edges.push((hi+2) as u32);
        }
        if lo == 0 { set.eof = true; }
    };
    set.past = auto.edges.len;
    save_set(src, auto, set, at, len);
}

// ---- states --------------------------------------------------------------

const UNSET = 0xfffffffe;

fn automaton(src: Source&, auto: Automata&, lang: language::Language&, keywords: bool) {
    let base = lang.lex_state_at.len;
    if keywords != (base > 0) { fail(src, "lexers out of order"); }
    if auto.sets.len == 0 {
        auto.sets.resize(1 << 17, -1);
        auto.row_slots.resize(1 << 18, -1);
        lang.lex_wide_at.push(0);
    }
    while !accept_word(src, "switch") {
        if src.text[src.at] == 0 { fail(src, "expected the lexer states"); }
        if at_word(src) { let _ = word(src); } else { src.at += 1; }
    }
    expect(src, '(');
    expect_word(src, "state");
    expect(src, ')');
    expect(src, '{');
    var states = 0;
    while accept_word(src, "case") {
        if value(src) != states { fail(src, "lexer states out of order"); }
        expect(src, ':');
        state(src, auto, lang, base);
        states += 1;
    }
    expect_word(src, "default");
    expect(src, ':');
    expect_word(src, "return");
    let _ = skip_value(src);
    expect(src, ';');
    expect(src, '}');
    expect(src, '}');
    if keywords { lang.keyword_states = states; } else { lang.lex_states = states; }
}

fn state(src: Source&, auto: Automata&, lang: language::Language&, base: i64) {
    var symbol = language::ERROR;
    var columns: u32[130] = [UNSET; 130];
    auto.pieces.clear();
    auto.pieces.push(Piece { start: 128, move: UNSET });
    loop {
        let name = word(src);
        if name == "END_STATE" {
            expect(src, '(');
            expect(src, ')');
            expect(src, ';');
            break;
        }
        if name == "if" {
            expect(src, '(');
            let set = condition(src, auto);
            expect(src, ')');
            paint(auto, columns, set, move_to(src, word(src), base));
        } else if name == "ADVANCE_MAP" {
            advance_map(src, auto, columns, base);
        } else if name == "ACCEPT_TOKEN" {
            expect(src, '(');
            symbol = value(src);
            expect(src, ')');
        } else {
            // An unconditional move takes every character that is left.
            paint(auto, columns, complement(auto, Set { first: auto.edges.len, past: auto.edges.len, .. }),
                  move_to(src, name, base));
        }
        let _ = accept(src, ';');
    }
    let set = character_set(auto, lang, columns);
    if set > 0xffff { fail(src, "too many character sets"); }
    lang.lex_state_at.push(state_row(auto, lang, (symbol | set << 16) as u32));
}

fn move_to(src: Source&, name: const u8[:], base: i64) -> u32 {
    let skips = name == "SKIP";
    if !skips && name != "ADVANCE" { fail(src, "unknown lexer action"); }
    expect(src, '(');
    let target = base+value(src);
    expect(src, ')');
    (target | (if skips { language::LEX_SKIP } else { 0 })) as! u32
}

// Assigns a move to the members of a set that no earlier test took.
fn paint(auto: Automata&, columns: u32[130]&, set: Set, move: u32) {
    if set.eof && columns[EOF_COLUMN] == UNSET { columns[EOF_COLUMN] = move; }
    var i = set.first;
    while i < set.past {
        let lo = auto.edges[i] as i64-1;
        let hi = auto.edges[i+1] as i64-1;
        if lo < 0 && columns[BAD_COLUMN] == UNSET { columns[BAD_COLUMN] = move; }
        for c in max(lo, 0)..min(hi, 128) { if columns[c] == UNSET { columns[c] = move; } }
        i += 2;
        if hi > 128 { paint_wide(auto, set, move); break; }
    }
    auto.edges.clear();
}

fn paint_wide(auto: Automata&, set: Set, move: u32) {
    var i = set.first;
    while i < set.past && auto.edges[i] <= 129 { i += 1; }
    var inside = (i-set.first) & 1 == 1;
    auto.scratch.clear();
    for piece, k in auto.pieces {
        let past: i64 = if k+1 < auto.pieces.len { auto.pieces[k+1].start } else { LAST };
        var start: i64 = piece.start;
        while start < past {
            put_piece(auto, start, if inside && piece.move == UNSET { move } else { piece.move });
            let edge = if i < set.past { auto.edges[i] as i64-1 } else { LAST };
            if edge <= past && i < set.past { inside = !inside; i += 1; }
            start = min(edge, past);
        }
    }
    auto.pieces.clear();
    auto.pieces.append(auto.scratch);
}

fn put_piece(auto: Automata&, start: i64, move: u32) {
    if auto.scratch.len > 0 && auto.scratch[auto.scratch.len-1].move == move { return; }
    auto.scratch.push(Piece { start: start as u32, move: move });
}

// Pairs of a character and its target state. Unlike the other tests a pair
// for character zero also matches the end of input.
fn advance_map(src: Source&, auto: Automata&, columns: u32[130]&, base: i64) {
    expect(src, '(');
    while !accept(src, ')') {
        let ch = value(src);
        expect(src, ',');
        let target = (base+value(src)) as u32;
        paint(auto, columns, interval(auto, ch, ch+1), target);
        if !accept(src, ',') { expect(src, ')'); break; }
    }
}

// ---- shared rows ---------------------------------------------------------

fn class_of(auto: Automata&, move: u32) -> i64 {
    let wanted = if move == UNSET { language::LEX_NONE as u32 } else { move };
    for known, i in auto.moves { if known == wanted { return i; } }
    auto.moves.push(wanted);
    auto.moves.len-1
}

// Numbers the distinct moves of a state and finds or adds the character
// set that maps to these numbers. At most 65535 states and their moves
// leave both tables half empty.
fn character_set(auto: Automata&, lang: language::Language&, columns: const u32[130]&) -> i64 {
    auto.moves.clear();
    auto.classes.clear();
    auto.wide_start.clear();
    auto.wide_class.clear();
    for move in columns { auto.classes.push(class_of(auto, move) as u8); }
    for piece in auto.pieces {
        auto.wide_start.push(piece.start);
        auto.wide_class.push(class_of(auto, piece.move) as u16);
    }
    let hash = hash_combine(hash(auto.classes[..]),
                            hash_combine(hash(bytes_of(auto.wide_start)), hash(bytes_of(auto.wide_class))));
    let mask = auto.sets.len-1;
    var slot = (hash as! i64) & mask;
    while auto.sets[slot] >= 0 {
        if same_set(auto, lang, auto.sets[slot]) { return auto.sets[slot]; }
        slot = (slot+1) & mask;
    }
    let set = lang.lex_wide_at.len-1;
    auto.sets[slot] = set as! i32;
    lang.lex_columns.append(auto.classes);
    lang.lex_wide_start.append(auto.wide_start);
    lang.lex_wide_class.append(auto.wide_class);
    lang.lex_wide_at.push(lang.lex_wide_start.len as u32);
    set
}

fn same_set(auto: const Automata&, lang: const language::Language&, set: i64) -> bool {
    let first = lang.lex_wide_at[set];
    let past = lang.lex_wide_at[set+1];
    let at = set*language::LEX_COLUMNS;
    lang.lex_columns[at..at+language::LEX_COLUMNS] == auto.classes[..] &&
        lang.lex_wide_start[first..past] == auto.wide_start[..] &&
        lang.lex_wide_class[first..past] == auto.wide_class[..]
}

fn state_row(auto: Automata&, lang: language::Language&, head: u32) -> u32 {
    let hash = hash_combine(hash(head), hash(bytes_of(auto.moves)));
    let mask = auto.row_slots.len-1;
    var slot = (hash as! i64) & mask;
    while auto.row_slots[slot] >= 0 {
        let row = auto.rows[auto.row_slots[slot]];
        if lang.lex_code[row.at] == head && lang.lex_code[row.at+1..row.at+row.len] == auto.moves[..] { return row.at as u32; }
        slot = (slot+1) & mask;
    }
    auto.row_slots[slot] = auto.rows.len as! i32;
    let at = lang.lex_code.len;
    auto.rows.push(Row { at: at, len: auto.moves.len+1 });
    lang.lex_code.push(head);
    lang.lex_code.append(auto.moves);
    at as u32
}
