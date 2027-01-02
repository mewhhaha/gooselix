// helix-lsp/src/lib.rs. Per-document line starts keep diagnostics and edits
// from rescanning the file for every location in a server response.
namespace lsp;

import std;
import binary;
import core.line_ending;
import stdx.path;
import stdx.uri;
import platform.linux;
import lsp_types.lib;
import core.selection;
import core.diff;
import core.transaction;

struct Document {
    text: const u8[:],
    starts: const i64[:],
    encoding: OffsetEncoding = OffsetEncoding.Utf16,
}

fn between_crlf(text: const u8[:], pos: i64) -> bool {
    pos > 0 && pos < text.len && text[pos - 1] == '\r' && text[pos] == '\n'
}

fn valid_boundary(text: const u8[:], at: i64) -> bool {
    at >= 0 && at <= text.len && (at == text.len || (text[at] & 192) != 128) && !between_crlf(text, at)
}

fn single_change(old: const u8[:], text: const u8[:]) -> diff::Change {
    let prefix, suffix = diff::equal_edges(old, text);
    // Expand a shared edge if it splits a CRLF. LSP has no position between
    // the two bytes of a single line ending.
    let a = prefix - (if between_crlf(old, prefix) || between_crlf(text, prefix) { 1 } else { 0 });
    let b = suffix - (if between_crlf(old, old.len - suffix) || between_crlf(text, text.len - suffix) { 1 } else { 0 });
    diff::Change { a, old.len - b, a, text.len - b }
}

// A file of short or empty lines may fit in the text buffer while one
// i64 per line would exceed the stack. Compact in place when that happens.
// In the sampled representation entry zero is the negated line count,
// and entry i holds the byte offset of line i * LINE_STRIDE.
let LINE_STRIDE = 16;

// LSP recognizes CR, LF and CRLF. Inspect eight bytes at a time and
// emit just the byte gaps after complete line endings. A CR at the end
// of one lane may be followed by LF in the next lane.
fn row_breaks<F>(text: const u8[:], start: i64, end: i64) {
    var p = start;
    while p+8 <= end {
        let w = binary::u64le(text, p);
        let lf = hx::newline_mask(w);
        var bits = lf | hx::newline_mask(w ^ 0x0707070707070707);
        while bits != 0 {
            let at = p+ctz(bits)/8;
            if text[at] == '\n' || at+1 == text.len || text[at+1] != '\n' { F(at+1); }
            bits &= bits-1;
        }
        p += 8;
    }
    while p < end {
        if text[p] == '\n' || (text[p] == '\r' && (p+1 == text.len || text[p+1] != '\n')) { F(p+1); }
        p++;
    }
}

fn index_document(text: const u8[:], starts: i64[>..]&, compact_at: i64 = 0) {
    starts.clear();
    starts.push(0);
    let budget = unix::document_limit() / 8;
    let limit = if compact_at > 0 { min(compact_at, budget) } else { budget };
    var lines = 1;
    var sampled = false;
    row_breaks(text, 0, text.len) { next =>
        if !sampled && lines >= limit {
            var j = 1;
            while j * LINE_STRIDE < starts.len {
                starts[j] = starts[j * LINE_STRIDE];
                j++;
            }
            starts.pop_n(starts.len - j);
            sampled = true;
        }
        if !sampled || lines % LINE_STRIDE == 0 { starts.push(next); }
        lines++;
    };
    if sampled { starts[0] = -lines; }
}

// In a dense index the first line always starts at zero. Use this
// slot for a shared adjustment on subsequent offsets, so an edit near
// the beginning does not have to update every later line. Nonnegative
// codes interleave zero, negative and positive shifts. Negative
// entries retain their original meaning for a sampled index.
fn row_shift(starts: const i64[:]) -> i64 {
    if starts.len == 0 || starts[0] <= 0 { return 0; }
    let code = starts[0];
    if (code & 1) == 0 { code/2 } else { -1-code/2 }
}

fn first_row_after(starts: const i64[:], byte: i64) -> i64 {
    let target = byte-row_shift(starts);
    var a = 1;
    var b = starts.len;
    while a < b {
        let mid = a+(b-a)/2;
        if starts[mid] <= target { a = mid+1; } else { b = mid; }
    }
    a
}

// Changes a shared offset for all rows, where that leaves the longest
// run of rows between two edits alone.
fn shift_rows(starts: i64[>..]&, count: i64, edits: const hx::Edit[:], rows: const hx::Edit[:]) {
    var bias = row_shift(starts);
    var moved = 0;
    if starts[0] >= 0 && count >= 4096 {
        var shift = 0;
        var longest = rows[0].start-1;
        for op, i in edits {
            shift += op.b-op.a-(op.end-op.start);
            let run = (if i+1 < rows.len { rows[i+1].start } else { count })-rows[i].end;
            if run > longest && abs(bias+shift) < (1<<40) { longest = run; moved = shift; }
        }
        bias += moved;
        starts[0] = if bias < 0 { -2*bias-1 } else { 2*bias };
    }
    var i = 1;
    var shift = -moved;
    for row, n in rows {
        let past = row.start+(i-(if n > 0 { rows[n-1].end } else { 1 }));
        if shift != 0 { for j in i..past { starts[j] += shift; } }
        for j in past..past+row.b-row.a { starts[j] -= bias; }
        i = past+row.b-row.a;
        shift += edits[n].b-edits[n].a-(edits[n].end-edits[n].start);
    }
    if shift != 0 { for j in i..count { starts[j] += shift; } }
}

// Entries are added and removed only past COUNT, so that slices of the
// index stay valid. A validated edit cannot split a CRLF on either side.
// Its replaced starts therefore lie in (start, end]. Insertions come from
// DATA, and BREAKS tells whether the edits removed a line break.
fn patch_rows(starts: i64[>..]&, count: i64&, edits: const hx::Edit[:], data: const u8[:],
              breaks: bool = false, compact_at: i64 = 0) -> bool {
    if count == 0 || edits.len == 0 { return count > 0; }
    var rows: hx::Edit[>..] = [];
    var fresh: i64[>..] = [];
    var shift = 0;
    for op in edits {
        let a = fresh.len;
        row_breaks(data[..op.b], op.a, op.b) { at => fresh.push(at-op.a+op.start+shift) };
        let first = first_row_after(starts[..count], op.start);
        rows.push(hx::Edit { start: first, end: first_row_after(starts[..count], op.end), a: a, b: fresh.len });
        shift += op.b-op.a-(op.end-op.start);
    }
    var delta = 0;
    for row in rows { delta += row.b-row.a-(row.end-row.start); }
    if starts[0] < 0 {
        // Keep the stride unless a newline in a sampled region changed.
        if breaks || fresh.len > 0 { return false; }
        for &row in rows { row.end = row.start; }
        delta = 0;
    } else {
        let budget = unix::document_limit()/8;
        if count+delta > (if compact_at > 0 { min(compact_at, budget) } else { budget }) { return false; }
    }
    while starts.len < count+delta { starts.push(0); }
    hx::move_gaps(starts[..], 0, 0, count, rows, fresh);
    count += delta;
    shift_rows(starts, count, edits, rows);
    true
}

fn indexed_lines(starts: const i64[:]) -> i64 {
    if starts.len > 0 && starts[0] < 0 { return -starts[0]; }
    starts.len
}

fn next_row(text: const u8[:], at: i64) -> i64 {
    for p in at..text.len {
        if text[p] == '\n' { return p + 1; }
        if text[p] == '\r' {
            if p + 1 < text.len && text[p + 1] == '\n' { return p + 2; }
            return p + 1;
        }
    }
    text.len
}

fn indexed_start(text: const u8[:], starts: const i64[:], row: i64) -> i64 {
    if row <= 0 { return 0; }
    if row >= indexed_lines(starts) { return text.len; }
    if starts[0] >= 0 { return starts[row]+row_shift(starts); }
    let i = row / LINE_STRIDE;
    var p = if i == 0 { 0 } else { starts[i] };
    for _ in row % LINE_STRIDE { p = next_row(text, p); }
    p
}

fn line_end(doc: Document, row: i64) -> i64 {
    if row + 1 >= indexed_lines(doc.starts) { return doc.text.len; }
    var end = indexed_start(doc.text, doc.starts, row + 1) - 1;
    if end > 0 && doc.text[end] == '\n' && doc.text[end - 1] == '\r' { end--; }
    end
}

fn units(c: u8, encoding: OffsetEncoding) -> i64 {
    if encoding == OffsetEncoding.Utf8 { return 1; }
    if (c & 192) == 128 { return 0; }
    if encoding == OffsetEncoding.Utf16 && c >= 240 { return 2; }
    1
}

fn lsp_pos_to_pos(doc: Document, pos: Position) -> i64 {
    if pos.line < 0 || pos.character < 0 { return -1; }
    if pos.line >= indexed_lines(doc.starts) { return doc.text.len; }
    let start = indexed_start(doc.text, doc.starts, pos.line);
    let end = line_end(doc, pos.line);
    if doc.encoding == OffsetEncoding.Utf8 {
        return hx::floor_char(doc.text, start + min(end - start, pos.character));
    }
    var seen = 0;
    for i in start..end {
        let n = units(doc.text[i], doc.encoding);
        if n > 0 && seen + n > pos.character { return i; }
        seen += n;
    }
    end
}

fn row_for_byte(doc: Document, byte: i64) -> i64, i64 {
    var a = first_row_after(doc.starts, byte)-1;
    var start = if a == 0 { 0 } else { doc.starts[a]+row_shift(doc.starts) };
    if doc.starts.len > 0 && doc.starts[0] < 0 {
        a *= LINE_STRIDE;
        let last = min(a + LINE_STRIDE, indexed_lines(doc.starts));
        while a + 1 < last {
            let next = next_row(doc.text, start);
            if next > byte { break; }
            start = next;
            a++;
        }
    }
    return a, start;
}

fn pos_to_lsp_pos(doc: Document, pos: i64) -> Position {
    let byte = hx::floor_char(doc.text, pos);
    let a, start = row_for_byte(doc, byte);
    let end = min(byte, line_end(doc, a));
    if doc.encoding == OffsetEncoding.Utf8 { return Position { a, end - start }; }
    var character = 0;
    for c in doc.text[start..end] { character += units(c, doc.encoding); }
    Position { a, character }
}

fn advance_position(pos: Position, text: const u8[:], encoding: OffsetEncoding) -> Position {
    var p = pos;
    for c, i in text {
        if c == '\r' || c == '\n' {
            if c != '\n' || i == 0 || text[i - 1] != '\r' { p.line++; }
            p.character = 0;
        } else {
            p.character += units(c, encoding);
        }
    }
    p
}

fn range_to_lsp_range(doc: Document, r: hx::Range) -> Range {
    Range { pos_to_lsp_pos(doc, hx::lo(r)), pos_to_lsp_pos(doc, hx::hi(r)) }
}

fn lsp_range_to_range(doc: Document, r: Range) -> hx::Range {
    let start = lsp_pos_to_pos(doc, r.start);
    let end = lsp_pos_to_pos(doc, r.end);
    if start < 0 || end < 0 { return hx::point(-1); }
    // Some servers emit reversed ranges. VS Code caps the start at the end.
    hx::range(min(start, end), end)
}

fn find_completion_range(text: const u8[:], replace: bool, cursor: i64) -> hx::Range {
    var a = cursor;
    var b = cursor;
    while a > 0 && hx::char_is_word(hx::char_before(text, a)) { a = hx::prev_char(text, a); }
    if replace {
        while b < text.len && hx::char_is_word(hx::char_at(text, b)) { b = hx::next_char(text, b); }
    }
    hx::range(a, b)
}

fn completion_range(text: const u8[:], primary: i64, replacement: hx::Range,
                    replace: bool, cursor: i64) -> hx::Range {
    if replacement.anchor >= 0 && replacement.head >= replacement.anchor && replacement.head <= text.len {
        let a = replacement.anchor + cursor - primary;
        let b = replacement.head + cursor - primary;
        if a >= 0 && b <= text.len && text[a..b] == hx::fragment(text, replacement) {
            return hx::range(a, b);
        }
    }
    find_completion_range(text, replace, cursor)
}

fn encode_uri(path: const u8[:], out: u8[>..]&) {
    let _ = uri::from_file_path(path, out);
}

// A server may spell a path with repeated slashes, dots or a final slash.
fn decode_uri(value: const u8[:], out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    uri::to_file_path(value, raw) && path::canonicalize(raw, out)
}
