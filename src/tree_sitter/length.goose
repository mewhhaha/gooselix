// Port of Tree-sitter's point.h and length.h, see LICENSE-tree-sitter.
// Positions are 32 bits wide and wrap as they do in C. An undefined
// position has a column but no bytes.
namespace sitter;

struct Point { row: u32 = 0, column: u32 = 0 }

struct Length { bytes: u32 = 0, row: u32 = 0, column: u32 = 0 }

struct Range {
    start_byte: u32 = 0,
    end_byte: u32 = 0,
    start: Point = Point {},
    end: Point = Point {},
}

struct InputEdit {
    start_byte: u32, old_end_byte: u32, new_end_byte: u32,
    start: Point, old_end: Point, new_end: Point,
}

const MAX_BYTE: u32 = 0xffffffff;

inline fn point_add(a: Point, b: Point) -> Point {
    if b.row > 0 { return Point { row: a.row+b.row, column: b.column }; }
    Point { row: a.row, column: a.column+b.column }
}

inline fn point_sub(a: Point, b: Point) -> Point {
    if a.row > b.row { return Point { row: a.row-b.row, column: a.column }; }
    Point { row: 0, column: if a.column >= b.column { a.column-b.column } else { 0 } }
}

inline fn point_lt(a: Point, b: Point) -> bool { a.row < b.row || (a.row == b.row && a.column < b.column) }
inline fn point_lte(a: Point, b: Point) -> bool { !point_lt(b, a) }

fn undefined_length() -> Length { Length { column: 1, .. } }
fn max_length() -> Length { Length { bytes: MAX_BYTE, row: MAX_BYTE, column: MAX_BYTE } }
inline fn is_undefined(a: Length) -> bool { a.bytes == 0 && a.column != 0 }

// Copies the numbers one by one. The usual copy of a structure reads two of
// them at once, for which the processor has to wait if they were just written.
inline fn set_length(to: Length&, bytes: u32, row: u32, column: u32) {
    to.bytes = bytes;
    to.row = row;
    to.column = column;
}
inline fn copy_length(to: Length&, from: const Length&) { set_length(to, from.bytes, from.row, from.column); }

inline fn length_at(bytes: u32, at: Point) -> Length { Length { bytes: bytes, row: at.row, column: at.column } }
inline fn extent(a: Length) -> Point { Point { row: a.row, column: a.column } }

inline fn length_add(a: Length, b: Length) -> Length {
    if b.row > 0 { return Length { bytes: a.bytes+b.bytes, row: a.row+b.row, column: b.column }; }
    Length { bytes: a.bytes+b.bytes, row: a.row, column: a.column+b.column }
}

inline fn length_sub(a: Length, b: Length) -> Length {
    length_at(if a.bytes >= b.bytes { a.bytes-b.bytes } else { 0 }, point_sub(extent(a), extent(b)))
}

// The same as length_sub without copies.
inline fn set_difference(to: Length&, a: const Length&, b: const Length&) {
    let bytes = if a.bytes >= b.bytes { a.bytes-b.bytes } else { 0 };
    if a.row > b.row { set_length(to, bytes, a.row-b.row, a.column); }
    else { set_length(to, bytes, 0, if a.column >= b.column { a.column-b.column } else { 0 }); }
}

fn length_saturating_sub(a: Length, b: Length) -> Length {
    if a.bytes > b.bytes { length_sub(a, b) } else { Length {} }
}

fn length_min(a: Length, b: Length) -> Length { if a.bytes < b.bytes { a } else { b } }

fn edit_range(range: Range&, edit: InputEdit) {
    if range.end_byte >= edit.old_end_byte {
        if range.end_byte != MAX_BYTE {
            range.end_byte = edit.new_end_byte+(range.end_byte-edit.old_end_byte);
            range.end = point_add(edit.new_end, point_sub(range.end, edit.old_end));
            if range.end_byte < edit.new_end_byte {
                range.end_byte = MAX_BYTE;
                range.end = Point { row: MAX_BYTE, column: MAX_BYTE };
            }
        }
    } else if range.end_byte > edit.start_byte {
        range.end_byte = edit.start_byte;
        range.end = edit.start;
    }
    if range.start_byte >= edit.old_end_byte {
        range.start_byte = edit.new_end_byte+(range.start_byte-edit.old_end_byte);
        range.start = point_add(edit.new_end, point_sub(range.start, edit.old_end));
        if range.start_byte < edit.new_end_byte {
            range.start_byte = MAX_BYTE;
            range.start = Point { row: MAX_BYTE, column: MAX_BYTE };
        }
    } else if range.start_byte > edit.start_byte {
        range.start_byte = edit.start_byte;
        range.start = edit.start;
    }
}
