// Port of helix-core/src/position.rs. Raw columns count graphemes, visual
// columns count terminal cells. Neither is a UTF-8 byte offset.
namespace hx;

import std;
import core.chars;
import core.graphemes;
import core.line_ending;

struct Position { row: i64 = 0, col: i64 = 0 }

fn traverse(start: Position, text: const u8[:]) -> Position {
    var p = start;
    var i = 0;
    while i < text.len {
        if text[i] == '\n' { p.row += 1; p.col = 0; }
        else { p.col += 1; }
        i = next_char(text, i);
    }
    return p;
}

fn first_non_whitespace(text: const u8[:], pos: i64) -> i64 {
    var i = line_start(text, pos);
    while i < text.len && char_is_whitespace(char_at(text, i)) { i = next_grapheme(text, i); }
    return i;
}

fn raw_col(text: const u8[:], pos: i64) -> i64 {
    let end = floor_grapheme(text, pos);
    var i = line_start(text, end);
    var col = 0;
    while i < end {
        i = next_grapheme(text, i);
        col += 1;
    }
    return col;
}

fn coords_at_pos(text: const u8[:], pos: i64) -> Position {
    Position { row: line_number(text, pos), col: raw_col(text, pos) }
}

fn visual_col(text: const u8[:], pos: i64, tab_width: i64) -> i64 {
    let end = floor_grapheme(text, pos);
    var i = line_start(text, end);
    var col = 0;
    while i < end {
        col += grapheme_width(text, i, col, tab_width);
        i = next_grapheme(text, i);
    }
    return col;
}

fn visual_coords_at_pos(text: const u8[:], pos: i64, tab_width: i64) -> Position {
    Position { row: line_number(text, pos), col: visual_col(text, pos, tab_width) }
}

// Cursor positions stop before the line ending. Raw range endpoints may go
// one grapheme farther, reaching the start of the following line.
fn pos_at_coords(text: const u8[:], coords: Position, limit_before_line_ending: bool) -> i64 {
    var start = line_pos(text, coords.row);
    if limit_before_line_ending && start == text.len && text.len > 0 {
        start = line_start(text, text.len - 1);
    }
    let end = if limit_before_line_ending { line_end(text, start) } else { next_line(text, start) };
    return offset_graphemes(text[..end], start, max(0, coords.col));
}

// The starting position of a tab or wide grapheme owns all of its cells.
fn pos_at_visual_col(text: const u8[:], start: i64, column: i64, tab_width: i64) -> i64 {
    var i = clamp(start, 0, text.len);
    var col = 0;
    while i < text.len && col < column {
        if text[i] == '\n' || (text[i] == '\r' && i + 1 < text.len && text[i + 1] == '\n') { break; }
        col += grapheme_width(text, i, col, tab_width);
        if col > column { break; }
        i = next_grapheme(text, i);
    }
    return i;
}

fn pos_at_visual_coords(text: const u8[:], coords: Position, tab_width: i64) -> i64 {
    let start = line_start(text, line_pos(text, coords.row));
    return pos_at_visual_col(text, start, coords.col, tab_width);
}
