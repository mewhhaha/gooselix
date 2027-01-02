// Port of helix-core/src/line_ending.rs with Helix's default LF/CRLF mode.
// Indices in all text APIs are UTF-8 byte gaps. Line and column numbers are
// zero based. A trailing newline gives the document an empty last line.
namespace hx;

import std;
import binary;
import stdx.byte_lanes;
import stdx.bytes;

fn str_is_line_ending(s: const u8[:]) -> bool {
    s == "\n" || s == "\r\n"
}

fn get_line_ending(line: const u8[:]) -> const u8[:] {
    if line.len == 0 || line[line.len - 1] != '\n' { return ""; }
    if line.len >= 2 && line[line.len - 2] == '\r' { return "\r\n"; }
    "\n"
}

// The next LF, or the end of the text.
fn next_lf(text: const u8[:], pos: i64) -> i64 {
    bytes::next(text, clamp(pos, 0, text.len), '\n')
}

fn auto_detect_line_ending(text: const u8[:]) -> const u8[:] {
    let i = next_lf(text, 0);
    if i < text.len && i > 0 && text[i-1] == '\r' { return "\r\n"; }
    "\n"
}

fn line_start(text: const u8[:], pos: i64) -> i64 {
    var p = clamp(pos, 0, text.len);
    while p >= 8 {
        let lanes = newline_mask(binary::u64le(text, p-8));
        if lanes != 0 { return p-clz(lanes)/8; }
        p -= 8;
    }
    while p > 0 && text[p-1] != '\n' { p--; }
    p
}

// First gap after the line containing pos, clamped to EOF.
fn next_line(text: const u8[:], pos: i64) -> i64 {
    let p = next_lf(text, pos);
    min(p+1, text.len)
}

fn prev_line(text: const u8[:], pos: i64) -> i64 {
    line_start(text, line_start(text, pos) - 1)
}

// The gap before the line ending, or EOF for an unterminated line.
fn line_end(text: const u8[:], pos: i64) -> i64 {
    let p = next_lf(text, pos);
    if p < text.len && p > 0 && text[p - 1] == '\r' { return p - 1; }
    p
}

inline fn newline_mask(word: u64) -> u64 {
    lanes::zero(word ^ 0x0a0a0a0a0a0a0a0a)
}

fn count_newlines(text: const u8[:]) -> i64 { count_newlines(text, text.len) }

fn count_newlines(text: const u8[:], pos: i64) -> i64 {
    let end = clamp(pos, 0, text.len);
    var n = 0;
    var p = 0;
    // The marks of four words fit in one, since each uses one bit per byte.
    while p + 32 <= end {
        n += popcount(newline_mask(binary::u64le(text, p)) >> 3 | newline_mask(binary::u64le(text, p+8)) >> 2 |
                      newline_mask(binary::u64le(text, p+16)) >> 1 | newline_mask(binary::u64le(text, p+24)));
        p += 32;
    }
    while p + 8 <= end {
        n += popcount(newline_mask(binary::u64le(text, p)));
        p += 8;
    }
    while p < end {
        if text[p] == '\n' { n++; }
        p++;
    }
    n
}

fn nth_newline(text: const u8[:], row: i64) -> i64 {
    if row <= 0 { return 0; }
    var n = 0;
    var p = 0;
    while p + 8 <= text.len {
        let count = popcount(newline_mask(binary::u64le(text, p)));
        if n + count >= row { break; }
        n += count;
        p += 8;
    }
    while p < text.len {
        if text[p] == '\n' {
            n++;
            if n == row { return p + 1; }
        }
        p++;
    }
    text.len
}

// Only complete documents with a session-unique, nonnegative revision
// opt into the active index. Slices and unversioned callers remain independent.
// A boundary stores the cumulative LF count up to its exclusive byte offset.
struct LineBoundary {
    past: i64 = 0,
    rows: i64 = 0,
}
const LINE_CHUNK = 2048;
var line_boundaries: LineBoundary[>..] = [];
// Common displacement of the stored byte offsets and LF counts. Keep
// the larger untouched run fixed when edits shift most chunk boundaries.
var line_origin = LineBoundary {};
var line_revision = -1;
// The revision while index_start() has seen only a part of the text.
const UNFINISHED = -2;
var line_epoch = 0;
var line_size = 0;

fn invalidate_lines() {
    line_epoch++;
    line_boundaries.clear();
    line_origin = LineBoundary {};
    line_revision = -1;
    line_size = 0;
}

// TEXT may also be the front of the active text (see live_text.goose).
fn lines_indexed(size: i64, revision: i64) -> bool {
    revision >= 0 && revision == line_revision && size <= line_size
}

inline fn line_boundary(i: i64) -> LineBoundary {
    let point = line_boundaries[i];
    LineBoundary { past: point.past+line_origin.past, rows: point.rows+line_origin.rows }
}

inline fn before_chunk(i: i64) -> LineBoundary {
    if i == 0 { return LineBoundary {}; }
    line_boundary(i-1)
}

fn previous_boundary(boundaries: const LineBoundary[:], i: i64) -> LineBoundary {
    if i == 0 { return LineBoundary {}; }
    boundaries[i - 1]
}

// Split a changed region into nearly equal sized pieces so only the end
// of the document may have a short final chunk. F counts the line breaks
// between two bytes.
fn append_boundaries<F>(out: LineBoundary[>..]&, past: i64) {
    var previous = previous_boundary(out, out.len);
    var parts = (past - previous.past + LINE_CHUNK - 1) / LINE_CHUNK;
    while parts > 0 {
        let n = (past - previous.past) / parts;
        previous.rows += F(previous.past, previous.past+n);
        previous.past += n;
        out.push(previous);
        parts--;
    }
}

// Index the start of a text that is still being read, while it is in the
// cache. index_lines() then adds the rest.
fn index_start(text: const u8[:]) {
    if line_revision != UNFINISHED { invalidate_lines(); line_revision = UNFINISHED; }
    let past = line_boundaries.len*LINE_CHUNK;
    let whole = (text.len-past)/LINE_CHUNK*LINE_CHUNK;
    append_boundaries(line_boundaries, past+whole) { a, b => count_newlines(text[a..b]) };
}

fn index_lines(text: const u8[:], revision: i64) {
    if lines_indexed(text.len, revision) && text.len == line_size { return; }
    if line_revision != UNFINISHED || revision < 0 { invalidate_lines(); }
    if revision < 0 { return; }
    append_boundaries(line_boundaries, text.len) { a, b => count_newlines(text[a..b]) };
    line_revision = revision;
    line_size = text.len;
}

// Return the revision of the index, or -1 if there is none for this text.
fn copy_lines(out: LineBoundary[>..]&, size: i64, revision: i64) -> i64 {
    out.clear();
    if !lines_indexed(size, revision) || size != line_size { return -1; }
    for i in line_boundaries.len { out.push(line_boundary(i)); }
    revision
}

fn restore_lines(boundaries: const LineBoundary[:], size: i64, revision: i64) {
    invalidate_lines();
    if revision < 0 { return; }
    line_boundaries.append(boundaries);
    line_revision = revision;
    line_size = size;
}

// Index of the first chunk strictly past a byte gap. At EOF this is the
// sentinel one past the last chunk, including in an empty document.
fn chunk_at_byte(pos: i64) -> i64 {
    var low = 0;
    var high = line_boundaries.len;
    let target = pos-line_origin.past;
    while low < high {
        let mid = low + (high - low) / 2;
        if line_boundaries[mid].past <= target { low = mid + 1; }
        else { high = mid; }
    }
    low
}

fn line_number(text: const u8[:], pos: i64, revision: i64 = -1) -> i64 {
    if !lines_indexed(text.len, revision) { return count_newlines(text, pos); }
    let p = clamp(pos, 0, text.len);
    let b = before_chunk(chunk_at_byte(p));
    b.rows + count_newlines(text[b.past..p], p-b.past)
}

fn line_count(text: const u8[:], revision: i64 = -1) -> i64 {
    if lines_indexed(text.len, revision) {
        return before_chunk(line_boundaries.len).rows + 1;
    }
    count_newlines(text, text.len) + 1
}

fn line_pos(text: const u8[:], row: i64, revision: i64 = -1) -> i64 {
    if row <= 0 { return 0; }
    if !lines_indexed(text.len, revision) { return nth_newline(text, row); }
    let i = chunk_at_row(row);
    let b = before_chunk(i);
    if i == line_boundaries.len || b.past >= text.len { return text.len; }
    b.past+nth_newline(text[b.past..min(text.len, line_boundary(i).past)], row-b.rows)
}

// Index of the chunk with the line break before ROW.
fn chunk_at_row(row: i64) -> i64 {
    var low = 0;
    var high = line_boundaries.len;
    let target = row-line_origin.rows;
    while low < high {
        let mid = (low+high)/2;
        if line_boundaries[mid].rows < target { low = mid+1; }
        else { high = mid; }
    }
    low
}

// Keep one of these per command over an immutable document. The interval
// [start, lf] includes both bytes of CRLF, while end excludes the CR.
// Several cursors on the same line can share indentation and tokens.
struct LineCursor { start: i64 = 0, end: i64 = 0, lf: i64 = -1 }

fn seek_line(text: const u8[:], line: LineCursor&, pos: i64, revision: i64 = -1) -> bool {
    let p = clamp(pos, 0, text.len);
    if p >= line.start && p <= line.lf { return false; }
    // A short scan is cheaper than an index lookup for ordinary lines.
    // Use the active index when a long line exceeds the scan window.
    let indexed = text.len > LINE_CHUNK && lines_indexed(text.len, revision);
    let left = if indexed { max(0, p-128) } else { 0 };
    let right = if indexed { min(text.len, p+128) } else { text.len };
    line.start = left+line_start(text[left..], p-left);
    line.lf = next_lf(text[..right], p);
    var row = -1;
    if line.start == left && left > 0 {
        row = line_number(text, p, revision);
        line.start = line_pos(text, row, revision);
    }
    if line.lf == right && right < text.len {
        if row < 0 { row = line_number(text, p, revision); }
        line.lf = if row+1 < line_count(text, revision) { line_pos(text, row+1, revision)-1 }
                  else { text.len };
    }
    line.end = line.lf;
    if line.lf > 0 && line.lf < text.len && text[line.lf-1] == '\r' { line.end--; }
    true
}

fn line_without_line_ending(text: const u8[:], row: i64) -> const u8[:] {
    let a = line_pos(text, row);
    text[a..line_end(text, a)]
}

fn end_without_line_ending(text: const u8[:]) -> i64 {
    text.len - get_line_ending(text).len
}
