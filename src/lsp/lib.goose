// helix-lsp/src/lib.rs. Per-document line starts keep diagnostics and edits
// from rescanning the file for every location in a server response.
namespace lsp;

import std;
import stdx.uri;
import platform.linux;
import lsp_types.lib;
import core.selection;
import core.diff;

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

// A file of short or empty lines may fit in the text buffer while one
// i64 per line would exceed the stack. Compact in place when that happens.
// In the sampled representation entry zero is the negated line count,
// and entry i holds the byte offset of line i * LINE_STRIDE.
let LINE_STRIDE = 16;

fn index_document(text: const u8[:], starts: i64[>..]&, compact_at: i64 = 0) {
    starts.clear();
    starts.push(0);
    let budget = unix::document_limit() / 8;
    let limit = if compact_at > 0 { min(compact_at, budget) } else { budget };
    var lines = 1;
    var sampled = false;
    for c, i in text {
        if c == '\n' || (c == '\r' && (i + 1 == text.len || text[i + 1] != '\n')) {
            if !sampled && lines >= limit {
                var j = 1;
                while j * LINE_STRIDE < starts.len {
                    starts[j] = starts[j * LINE_STRIDE];
                    j++;
                }
                starts.pop_n(starts.len - j);
                sampled = true;
            }
            if !sampled || lines % LINE_STRIDE == 0 { starts.push(i + 1); }
            lines++;
        }
    }
    if sampled { starts[0] = -lines; }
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
    if starts[0] >= 0 { return starts[row]; }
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

fn pos_to_lsp_pos(doc: Document, pos: i64) -> Position {
    let byte = hx::floor_char(doc.text, pos);
    var a = 0;
    var b = doc.starts.len;
    while a + 1 < b {
        let m = (a + b) / 2;
        if doc.starts[m] <= byte { a = m; } else { b = m; }
    }
    var start = if a == 0 { 0 } else { doc.starts[a] };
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

struct OrderedEdit { start: i64, end: i64, order: i64, value: const u8[:] }

fn generate_transaction_from_edits(doc: Document, edits: const TextEdit[:],
                                   changes: diff::Change[>..]&, data: u8[>..]&) {
    assert(changes.len == 0 && data.len == 0);
    var ordered: OrderedEdit[>..] = [];
    for e, i in edits {
        let start = lsp_pos_to_pos(doc, e.range.start);
        let end = lsp_pos_to_pos(doc, e.range.end);
        if start >= 0 && end >= start {
            ordered.push(OrderedEdit { start, end, i, e.new_text });
        }
    }
    if ordered.len == 1 && ordered[0].start == 0 && ordered[0].end == doc.text.len {
        data.append(ordered[0].value);
        var minimal: diff::Change[>..] = [];
        diff::compare_ropes(doc.text, data, minimal);
        changes.append(minimal);
        return;
    }
    // Preserve insertion order for text edits at the same gap. Earlier
    // ranges win when a server sends overlapping edits (Helix #15514).
    sort(ordered) { a, b => a.start < b.start || (a.start == b.start && a.order < b.order) };
    var end = 0;
    for edit in ordered {
        if edit.start < end { continue; }
        let a = data.len;
        data.append(edit.value);
        changes.push(diff::Change { edit.start, edit.end, a, data.len });
        end = edit.end;
    }
}

fn encode_uri(path: const u8[:], out: u8[>..]&) {
    let _ = uri::from_file_path(path,out);
}

fn decode_uri(value: const u8[:], out: u8[>..]&) -> bool {
    return uri::to_file_path(value,out);
}
