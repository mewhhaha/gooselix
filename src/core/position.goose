// Port of helix-core/src/position.rs. Raw columns count graphemes, visual
// columns count terminal cells. Neither is a UTF-8 byte offset.
namespace hx;

import std;
import binary;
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

// Each of eight lines has a dense, movable window and a sparse index
// over the entire measured prefix. Both keep complete grapheme boundaries.
// Both counters are needed for tabs, wide glyphs and combining marks.
const COLUMN_INTERVAL = 1024;
const COLUMN_LINES = 8;
const COLUMN_POINTS = 512;
const COLUMN_SAMPLES = 256;
const SAMPLE_INTERVAL = 4096;
struct Column {
    byte: i64 = 0,
    raw: i64 = 0,
    visual: i64 = 0,
    leading: bool = true,
}
struct GraphemePositionCache {
    start: i64 = -1,
    tab: i64 = 0,
    used: i64 = 0,
    first: i64 = 0,
    count: i64 = 0,
    last: Column = Column {},
    samples: i64 = 0, stride: i64 = SAMPLE_INTERVAL,
}
var column_lines: GraphemePositionCache[COLUMN_LINES] = [GraphemePositionCache {}; COLUMN_LINES];
// All zero, so that they take no memory and no time before they are used.
var column_points: Column[COLUMN_LINES * COLUMN_POINTS] = [Column { leading: false, .. }; COLUMN_LINES * COLUMN_POINTS];
var column_samples: Column[COLUMN_LINES * COLUMN_SAMPLES] = [Column { leading: false, .. }; COLUMN_LINES * COLUMN_SAMPLES];
var column_clock = 0;
var column_epoch = -1;
var column_revision = -1;

fn column_index(slot: i64, point: i64) -> i64 {
    slot*COLUMN_POINTS + (column_lines[slot].first+point)%COLUMN_POINTS
}

// All checkpoints at or after the first changed gap may now lie inside
// a grapheme (including a newly joined CRLF). Earlier gaps remain valid.
fn invalidate_columns(first: i64, old_revision: i64, new_revision: i64) {
    if column_epoch != line_epoch || column_revision != old_revision { return; }
    for &line,i in column_lines {
        if line.start < 0 { continue; }
        if line.start >= first { line = GraphemePositionCache {}; continue; }
        if line.last.byte >= first { line.last = Column { byte:line.start, .. }; }
        while line.count > 0 && column_points[column_index(i,line.count-1)].byte >= first {
            line.count -= 1;
        }
        let base = i*COLUMN_SAMPLES;
        while line.samples > 0 && column_samples[base+line.samples-1].byte >= first {
            line.samples--;
        }
        if line.samples == 0 { line.stride = SAMPLE_INTERVAL; }
    }
    column_revision = new_revision;
}

fn cached_column_line(start: i64, tab_width: i64, revision: i64) -> i64 {
    if column_epoch != line_epoch || column_revision != revision {
        for &line in column_lines { line = GraphemePositionCache {}; }
        column_clock = 0;
        column_epoch = line_epoch;
        column_revision = revision;
    }
    column_clock += 1;
    var oldest = 0;
    for &line,i in column_lines {
        if line.start == start && line.tab == tab_width { line.used = column_clock; return i; }
        if line.used < column_lines[oldest].used { oldest = i; }
    }
    column_lines[oldest] = GraphemePositionCache {
        start:start, tab:tab_width, used:column_clock, last:Column { byte:start, .. }, ..
    };
    return oldest;
}

fn record_column(slot: i64, value: Column) {
    let line .= column_lines[slot];
    if line.count == COLUMN_POINTS { line.first = (line.first+1)%COLUMN_POINTS; line.count -= 1; }
    column_points[column_index(slot,line.count)] = value;
    line.count += 1;

    let base = slot*COLUMN_SAMPLES;
    let last = if line.samples == 0 { line.start } else { column_samples[base+line.samples-1].byte };
    if value.byte-last < line.stride { return; }
    if line.samples == COLUMN_SAMPLES {
        // The line origin is implicit. Preserve every second sample,
        // including the last one, and double future spacing.
        line.samples /= 2;
        line.stride *= 2;
        for i in line.samples { column_samples[base+i] = column_samples[base+i*2+1]; }
        if value.byte-last < line.stride { return; }
    }
    column_samples[base+line.samples] = value;
    line.samples++;
}

enum ColumnUnit { Byte, Visual, Raw }
fn column_key(col: Column, unit: ColumnUnit) -> i64 {
    match unit {
        Byte => col.byte,
        Visual => col.visual,
        Raw => col.raw,
    }
}

fn lookup_column(slot: i64, target: i64, unit: ColumnUnit) -> Column {
    let line = column_lines[slot];
    var a = 0;
    var b = line.count;
    while a < b {
        let mid = a+(b-a)/2;
        if column_key(column_points[column_index(slot,mid)],unit) <= target { a = mid+1; }
        else { b = mid; }
    }
    var prev = if a == 0 { Column { byte:line.start, .. } } else { column_points[column_index(slot,a-1)] };
    if a == 0 || a == line.count {
        let base = slot*COLUMN_SAMPLES;
        a = 0;
        b = line.samples;
        while a < b {
            let mid = a+(b-a)/2;
            if column_key(column_samples[base+mid],unit) <= target { a = mid+1; }
            else { b = mid; }
        }
        if a > 0 && column_samples[base+a-1].byte > prev.byte { prev = column_samples[base+a-1]; }
    }
    if prev.byte < line.last.byte && column_key(line.last,unit) <= target { return line.last; }
    return prev;
}

// Eight ordinary one-cell ASCII bytes. A following non-ASCII scalar
// could join the last byte, so the caller checks the next byte as well.
inline fn plain_cells(word: u64) -> bool {
    const HIGH: u64 = 0x8080808080808080;
    const SPACES: u64 = 0x2020202020202020;
    (word & HIGH) == 0 && (((word | HIGH) - SPACES) & HIGH) == HIGH
}

// Skip blocks of ordinary ASCII that end before STOP and are followed by
// another ASCII byte.
fn plain_run_end(text: const u8[:], from: i64, stop: i64) -> i64 {
    var p = from;
    while p+32 <= stop && text[p+32] < 128 &&
          plain_cells(binary::u64le(text,p)) && plain_cells(binary::u64le(text,p+8)) &&
          plain_cells(binary::u64le(text,p+16)) && plain_cells(binary::u64le(text,p+24)) { p += 32; }
    p
}

// Walk scalars that need no context until the target, the given byte or the
// first other scalar.
fn column_run(text: const u8[:], from: Column, target: i64, unit: ColumnUnit, stop: i64) -> Column {
    let last_byte = if unit == ColumnUnit.Byte { target } else { text.len };
    let last_visual = if unit == ColumnUnit.Visual { target } else { from.visual+3*text.len };
    let last_raw = if unit == ColumnUnit.Raw { target } else { from.raw+text.len };
    var p = from.byte;
    var visual = from.visual;
    var raw = from.raw;
    var spaces = from.leading;
    var kind,size = cell_kind(text,p);
    while p < stop {
        let after = p+size;
        let next,next_size = cell_kind(text,after);
        let width = kind&CELL_WIDTH;
        if kind&next&CELL_ALONE == 0 || after > last_byte || visual+width > last_visual || raw == last_raw { break; }
        if text[p] != ' ' { spaces = false; }
        raw += 1;
        visual += width;
        p = after;
        kind = next;
        size = next_size;
        if size == 0 || text[p] == '\n' { break; }
    }
    Column { byte: p, raw: raw, visual: visual, leading: spaces }
}

fn column_at(text: const u8[:], start: i64, target: i64, unit: ColumnUnit,
             tab_width: i64, revision: i64) -> Column {
    prepare_cells();
    var col = Column { byte:clamp(start,0,text.len), .. };
    var slot = -1;
    var next = text.len+1;
    if lines_indexed(text.len,revision) {
        slot = cached_column_line(col.byte,tab_width,revision);
        col = lookup_column(slot,target,unit);
        let count = column_lines[slot].count;
        let newest = if count == 0 { start } else { column_points[column_index(slot,count-1)].byte };
        if count > 0 && (col.byte < column_points[column_index(slot,0)].byte ||
                         col.byte-newest >= COLUMN_INTERVAL) {
            // A jump outside the dense window starts a new one. Do not
            // keep extending only the furthest position ever visited.
            column_lines[slot].count = 0;
            next = col.byte + COLUMN_INTERVAL;
        } else { next = newest + COLUMN_INTERVAL; }
    }
    while col.byte < text.len {
        let remaining = target - column_key(col,unit);
        let p = col.byte;
        if remaining <= 0 || text[p] == '\n' ||
           (text[p] == '\r' && p+1 < text.len && text[p+1] == '\n') { break; }

        // Fast path for long runs of printable ASCII. Leave the byte
        // before any non-ASCII scalar for the ordinary grapheme walker.
        var plain_run = false;
        if remaining >= 8 && p+8 < text.len && text[p+8] < 128 {
            let word = binary::u64le(text,p);
            if plain_cells(word) {
                if word != 0x2020202020202020 { col.leading = false; }
                var after = p+8;
                if !col.leading { after = plain_run_end(text,after,min(next,min(p+remaining,text.len-1))); }
                col.byte = after;
                col.visual += after-p;
                col.raw += after-p;
                plain_run = true;
            }
        }
        // The first byte of a slice can continue a cluster before it.
        if !plain_run && text[p] >= 128 && p != start {
            col = column_run(text,col,target,unit,next);
            plain_run = col.byte > p;
        }
        if !plain_run {
            let cell = display_cell(text,p,col.visual,tab_width,p != start);
            let after = cell.after;
            if unit == ColumnUnit.Byte && after > target { break; }
            let width = cell.width;
            if unit == ColumnUnit.Visual && width > remaining { break; }
            if text[p] != ' ' && text[p] != '\t' { col.leading = false; }
            col.byte = after;
            col.raw += 1;
            col.visual += width;
        }
        if col.byte >= next {
            record_column(slot,col);
            next = col.byte + COLUMN_INTERVAL;
        }
    }
    if slot >= 0 { column_lines[slot].last = col; }
    return col;
}

fn column_at_byte(text: const u8[:], start: i64, pos: i64, tab_width: i64, revision: i64 = -1) -> Column {
    return column_at(text,start,pos,ColumnUnit.Byte,tab_width,revision);
}

fn column_at_visual(text: const u8[:], start: i64, col: i64, tab_width: i64, revision: i64 = -1) -> Column {
    return column_at(text,start,col,ColumnUnit.Visual,tab_width,revision);
}

fn position_line_start(text: const u8[:], pos: i64, revision: i64) -> i64 {
    if !lines_indexed(text.len,revision) { return line_start(text,pos); }
    return line_pos(text,line_number(text,pos,revision),revision);
}

fn raw_col(text: const u8[:], pos: i64, revision: i64 = -1) -> i64 {
    let start = position_line_start(text,pos,revision);
    return column_at_byte(text,start,pos,4,revision).raw;
}

fn coords_at_pos(text: const u8[:], pos: i64, revision: i64 = -1) -> Position {
    return Position { row:line_number(text,pos,revision),col:raw_col(text,pos,revision) };
}

fn visual_col(text: const u8[:], pos: i64, tab_width: i64, revision: i64 = -1) -> i64 {
    let start = position_line_start(text,pos,revision);
    return column_at_byte(text,start,pos,tab_width,revision).visual;
}

fn visual_coords_at_pos(text: const u8[:], pos: i64, tab_width: i64, revision: i64 = -1) -> Position {
    return Position { row:line_number(text,pos,revision),col:visual_col(text,pos,tab_width,revision) };
}

// Cursor positions stop before the line ending. Raw range endpoints may go
// one grapheme farther, reaching the start of the following line.
fn pos_at_coords(text: const u8[:], coords: Position, limit_before_line_ending: bool,
                 revision: i64 = -1) -> i64 {
    var start = line_pos(text,coords.row,revision);
    if limit_before_line_ending && start == text.len && text.len > 0 {
        start = position_line_start(text,text.len-1,revision);
    }
    let col = column_at(text,start,coords.col,ColumnUnit.Raw,4,revision);
    if !limit_before_line_ending && col.raw < coords.col { return next_grapheme(text,col.byte); }
    return col.byte;
}

// The starting position of a tab or wide grapheme owns all of its cells.
fn pos_at_visual_col(text: const u8[:], start: i64, column: i64, tab_width: i64,
                     revision: i64 = -1) -> i64 {
    return column_at_visual(text,start,column,tab_width,revision).byte;
}

fn pos_at_visual_coords(text: const u8[:], coords: Position, tab_width: i64, revision: i64 = -1) -> i64 {
    let row = clamp(coords.row,0,line_count(text,revision)-1);
    let start = line_pos(text,row,revision);
    return pos_at_visual_col(text,start,coords.col,tab_width,revision);
}
