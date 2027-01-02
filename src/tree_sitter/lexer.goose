// Port of Tree-sitter's lexer.c and its UTF-8 decoder, see
// LICENSE-tree-sitter. Generated lexers and external scanners read the
// source through advance, mark_end, get_column,
// is_at_included_range_start and eof.
namespace sitter;

import std;
import os;
import tree_sitter.length;

const BYTE_ORDER_MARK = 0xfeff;
const DECODE_ERROR = -1;
// A scanner can read far between two progress checks of the parser. It gets
// the source in pieces so that each new piece can test the deadline.
const CHUNK_SIZE = 65536;

// The document as one or two pieces, as a gap buffer holds it, with no
// character split between them. It may be an extract that begins at byte
// `origin` of the file.
struct Source {
    head: const u8[:],
    tail: const u8[:] = [],
    origin: i64 = 0,
    deadline_ns: i64 = 0,       // on clock_ns(), zero for none
    // When a parse from scratch started, and from when on to give it up if
    // the end is too far away to be reached at its pace. Zero for never.
    start_ns: i64 = 0,
    hopeless_ns: i64 = 0,
    expired: bool = false,
}

fn source_expired(source: Source&) -> bool {
    if !source.expired && source.deadline_ns != 0 { source.expired = clock_ns() >= source.deadline_ns; }
    source.expired
}

// The tree of a long source can take up gigabytes before its deadline.
fn check_pace(source: Source&, at: i64) {
    if source.hopeless_ns == 0 { return; }
    let now = clock_ns();
    if now < source.hopeless_ns { return; }
    let size = source.head.len+source.tail.len;
    if (now-source.start_ns)/1000*size > (source.deadline_ns-source.start_ns)/1000*at { source.expired = true; }
}

fn read_source(source: Source&, byte: i64) -> const u8[:] {
    let at = byte-source.origin;
    check_pace(source, at);
    if at < 0 || source_expired(source) { return source.head[..0]; }
    if at < source.head.len { return source.head[at..min(at+CHUNK_SIZE, source.head.len)]; }
    let rest = at-source.head.len;
    if rest >= source.tail.len { return source.tail[..0]; }
    source.tail[rest..min(rest+CHUNK_SIZE, source.tail.len)]
}

struct Lexer {
    source: Source&,
    // These cover everything if nothing else is asked for, never empty.
    ranges: const Range[:],
    lookahead: i32 = 0,
    result_symbol: i64 = 0,
    position: Length = Length {},
    token_start: Length = Length {},
    token_end: Length = Length {},
    chunk: const u8[:],
    chunk_start: i64 = 0,
    range: i64 = 0,             // equals ranges.len at the end of input
    lookahead_size: u32 = 0,
    did_get_column: bool = false,
    column: i64 = 0,            // negative if unknown
}

inline fn eof(l: const Lexer&) -> bool { l.range == l.ranges.len }

fn clear_chunk(l: Lexer&) {
    l.chunk = l.chunk[..0];
    l.chunk_start = 0;
}

fn get_chunk(l: Lexer&) {
    l.chunk_start = l.position.bytes;
    l.chunk = read_source(l.source, l.chunk_start);
    if l.chunk.len == 0 { l.range = l.ranges.len; }
}

inline fn is_trail(b: u8) -> bool { b & 0xc0 == 0x80 }

// ICU's U8_NEXT: only well-formed sequences, no surrogates. Returns the
// scalar and its size.
fn decode_utf8(s: const u8[:]) -> i32, u32 {
    let a: i32 = s[0];
    if a < 0x80 { return a, 1; }
    if a < 0xc2 || a > 0xf4 || s.len < 2 || !is_trail(s[1]) { return DECODE_ERROR, 1; }
    let b: i32 = s[1] & 63;
    if a < 0xe0 { return (a & 31) << 6 | b, 2; }
    if s.len < 3 || !is_trail(s[2]) { return DECODE_ERROR, 1; }
    let c: i32 = s[2] & 63;
    if a < 0xf0 {
        let point = (a & 15) << 12 | b << 6 | c;
        if point < 0x800 || (point >= 0xd800 && point < 0xe000) { return DECODE_ERROR, 1; }
        return point, 3;
    }
    if s.len < 4 || !is_trail(s[3]) { return DECODE_ERROR, 1; }
    let point = (a & 7) << 18 | b << 12 | c << 6 | (s[3] & 63);
    if point < 0x10000 || point > 0x10ffff { return DECODE_ERROR, 1; }
    return point, 4;
}

fn get_lookahead(l: Lexer&) {
    let rest = l.chunk[l.position.bytes-l.chunk_start..];
    if rest.len == 0 {
        l.lookahead = 0;
        l.lookahead_size = 1;
        return;
    }
    if rest[0] < 0x80 {
        l.lookahead = rest[0];
        l.lookahead_size = 1;
        return;
    }
    let point, size = decode_utf8(rest);
    l.lookahead = point;
    l.lookahead_size = size;
    // The chunk may have ended in the middle of a character.
    if point == DECODE_ERROR && rest.len < 4 {
        get_chunk(l);
        if l.chunk.len == 0 { return; }
        let again, longer = decode_utf8(l.chunk);
        l.lookahead = again;
        l.lookahead_size = longer;
    }
}

// Move to the first included position at or after the given one.
fn lexer_goto(l: Lexer&, position: const Length&) {
    if position.bytes != l.position.bytes { l.column = -1; }
    copy_length(l.position, position);
    for range, i in l.ranges {
        if range.end_byte <= position.bytes || range.end_byte == range.start_byte { continue; }
        if range.start_byte >= position.bytes { l.position = length_at(range.start_byte, range.start); }
        l.range = i;
        let at: i64 = l.position.bytes;
        if at < l.chunk_start || at >= l.chunk_start+l.chunk.len { clear_chunk(l); }
        l.lookahead_size = 0;
        l.lookahead = 0;
        return;
    }
    l.range = l.ranges.len;
    let last = l.ranges[l.ranges.len-1];
    l.position = length_at(last.end_byte, last.end);
    clear_chunk(l);
    l.lookahead_size = 1;
    l.lookahead = 0;
}

fn do_advance(l: Lexer&, skip: bool) {
    if l.lookahead_size > 0 {
        if l.lookahead == '\n' {
            l.position.row += 1;
            l.position.column = 0;
            l.column = 0;
        } else {
            let bom = l.lookahead == BYTE_ORDER_MARK && l.position.bytes == 0;
            if !bom && l.column >= 0 { l.column += 1; }
            l.position.column += l.lookahead_size;
        }
        l.position.bytes += l.lookahead_size;
    }

    loop {
        if eof(l) {
            if skip { copy_length(l.token_start, l.position); }
            clear_chunk(l);
            l.lookahead = 0;
            l.lookahead_size = 1;
            return;
        }
        let range .= l.ranges[l.range];
        if l.position.bytes < range.end_byte && range.end_byte != range.start_byte { break; }
        l.range += 1;
        if !eof(l) {
            let next .= l.ranges[l.range];
            l.position = length_at(next.start_byte, next.start);
        }
    }

    if skip { copy_length(l.token_start, l.position); }
    let at: i64 = l.position.bytes;
    if at < l.chunk_start || at >= l.chunk_start+l.chunk.len { get_chunk(l); }
    get_lookahead(l);
}

// Goes on to an ASCII character of the same chunk and range, as is mostly the
// case. False if there is more to it.
inline fn advance_in_line(l: Lexer&) -> bool {
    let next = l.position.bytes as i64+1-l.chunk_start;
    if l.lookahead_size != 1 || l.lookahead == '\n' || next <= 0 || next >= l.chunk.len || eof(l) ||
       l.position.bytes+1 >= l.ranges[l.range].end_byte { return false; }
    let ch = l.chunk[next];
    if ch >= 0x80 { return false; }
    l.position.bytes += 1;
    l.position.column += 1;
    if l.column >= 0 { l.column += 1; }
    l.lookahead = ch;
    true
}

fn advance(l: Lexer&, skip: bool) {
    if advance_in_line(l) { if skip { copy_length(l.token_start, l.position); } return; }
    if l.chunk.len > 0 { do_advance(l, skip); }
}

// Can be called repeatedly while longer matches are found.
inline fn mark_end(l: Lexer&) {
    if l.range == 0 || !is_at_included_range_start(l) { copy_length(l.token_end, l.position); return; }
    // A token that stops where an included range begins ends with the
    // previous range.
    let previous .= l.ranges[l.range-1];
    set_length(l.token_end, previous.end_byte, previous.end.row, previous.end.column);
}

// The number of characters since the start of the line. After a jump they
// have to be counted by reading the line again.
fn get_column(l: Lexer&) -> i64 {
    l.did_get_column = true;
    if l.column < 0 {
        let goal = l.position.bytes;
        let line = Length { bytes: goal-l.position.column, row: l.position.row, column: 0 };
        lexer_goto(l, line);
        l.column = 0;
        get_chunk(l);
        if !eof(l) {
            get_lookahead(l);
            while l.position.bytes < goal && !eof(l) && l.chunk.len > 0 { do_advance(l, false); }
        }
    }
    l.column
}

fn is_at_included_range_start(l: const Lexer&) -> bool {
    !eof(l) && l.position.bytes == l.ranges[l.range].start_byte
}

fn lexer_reset(l: Lexer&, position: const Length&) {
    if position.bytes != l.position.bytes { lexer_goto(l, position); }
}

fn lexer_start(l: Lexer&) {
    copy_length(l.token_start, l.position);
    set_length(l.token_end, 0, 0, 1);
    l.result_symbol = 0;
    l.did_get_column = false;
    if eof(l) { return; }
    if l.chunk.len == 0 { get_chunk(l); }
    if l.lookahead_size == 0 { get_lookahead(l); }
    if l.position.bytes == 0 {
        if l.lookahead == BYTE_ORDER_MARK { advance(l, true); }
        l.column = 0;
    }
}

// Extends `lookahead_end` to the last byte that decided the token.
fn lexer_finish(l: Lexer&, lookahead_end: u32&) {
    if is_undefined(l.token_end) { mark_end(l); }
    // The token may have ended before the range it starts in.
    if l.token_end.bytes < l.token_start.bytes { copy_length(l.token_start, l.token_end); }
    var end = l.position.bytes+1;
    // Up to four more bytes can decide that a sequence is invalid.
    if l.lookahead == DECODE_ERROR { end += 4; }
    if end > lookahead_end { lookahead_end = end; }
}

// Ranges have to be ordered and may touch but not overlap.
fn valid_ranges(ranges: const Range[:]) -> bool {
    var previous: u32 = 0;
    for range in ranges {
        if range.start_byte < previous || range.end_byte < range.start_byte { return false; }
        previous = range.end_byte;
    }
    true
}
