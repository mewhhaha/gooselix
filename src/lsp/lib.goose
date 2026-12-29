// helix-lsp/src/lib.rs. Per-document line starts keep diagnostics and edits
// from rescanning the file for every location in a server response.
namespace lsp;

import std;
import lsp_types.lib;
import core.selection;
import core.diff;

struct Document {
    text: const u8[:],
    starts: const i64[:],
    encoding: OffsetEncoding = OffsetEncoding.Utf16,
}

fn index_document(text: const u8[:], starts: i64[>..]&) {
    starts.clear();
    starts.push(0);
    for c, i in text {
        if c == '\n' || (c == '\r' && (i + 1 == text.len || text[i + 1] != '\n')) {
            starts.push(i + 1);
        }
    }
}

fn line_end(doc: Document, row: i64) -> i64 {
    if row + 1 >= doc.starts.len { return doc.text.len; }
    var end = doc.starts[row + 1] - 1;
    if end > doc.starts[row] && doc.text[end] == '\n' && doc.text[end - 1] == '\r' { end--; }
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
    if pos.line >= doc.starts.len { return doc.text.len; }
    let start = doc.starts[pos.line];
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
    let start = doc.starts[a];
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
    out.append("file://");
    let digits = "0123456789ABCDEF";
    for c in path {
        if ascii::is_alpha(c) || ascii::is_digit(c) || c == '/' || c == '-' ||
           c == '_' || c == '.' || c == '~' || c == ':' {
            out.push(c);
        } else {
            out.push('%');
            out.push(digits[c >> 4]);
            out.push(digits[c & 15]);
        }
    }
}

fn hex(c: u8) -> i64 {
    if ascii::is_digit(c) { return c - '0'; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    -1
}

fn decode_uri(uri: const u8[:], out: u8[>..]&) -> bool {
    var i = if starts_with(uri, "file:///") { 7 }
        else if starts_with(uri, "file://localhost/") { 16 }
        else if starts_with(uri, "file:/") && !starts_with(uri, "file://") { 5 }
        else { -1 };
    if i < 0 { return false; }
    var path: u8[>..] = [];
    while i < uri.len {
        let c = uri[i];
        if c == '#' || c == '?' { break; }
        if c == 0 { return false; }
        if c == '%' {
            if i + 2 >= uri.len { return false; }
            let a = hex(uri[i + 1]);
            let b = hex(uri[i + 2]);
            if a < 0 || b < 0 || (a == 0 && b == 0) { return false; }
            path.push((a * 16 + b) as u8);
            i += 3;
        } else { path.push(c); i++; }
    }
    out.append(path);
    true
}
