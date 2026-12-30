// Project a batch of protocol offsets against one immutable document.
// Generated files can put thousands of locations on the same long line.
// Sparse cumulative counts at byte multiples bound the work per lookup
// even when a server returns locations in arbitrary order.
namespace lsp;

import lsp.lib;

root struct PositionCursor {
    marks: u32[>..] = [],
    line: i64 = -1,
    start: i64 = 0, end: i64 = 0,
    last: i64 = 0, seen: i64 = 0,
}

let POSITION_STRIDE = 128;

fn reset_positions(cursor: PositionCursor&) {
    cursor.line = -1;
    cursor.marks.clear();
}

fn position_row(doc: Document, line: i64, start: i64, cursor: PositionCursor&) {
    cursor.line = line;
    cursor.start = start;
    cursor.end = line_end(doc, line);
    cursor.last = start;
    cursor.seen = 0;
}

// Stop at the first bound reached. Incoming locations limit the character
// count. Outgoing requests limit the byte offset. Both directions can use
// a checkpoint on a UTF-8 continuation byte because its contribution is zero.
fn seek_position(doc: Document, cursor: PositionCursor&, bytes: i64, characters: i64) {
    // Only checkpoints strictly inside the line belong to it. A +1 bias
    // distinguishes initialized counts from holes in the sparse index.
    let first = cursor.start / POSITION_STRIDE + 1;
    var low = first;
    var high = min(cursor.marks.len, (bytes + POSITION_STRIDE - 1) / POSITION_STRIDE);
    while low < high {
        let mid = (low + high) / 2;
        let n = cursor.marks[mid] as i64;
        if n == 0 || n - 1 > characters { high = mid; }
        else { low = mid + 1; }
    }
    var a = if low == first { cursor.start } else { (low - 1) * POSITION_STRIDE };
    var seen = if low == first { 0 } else { (cursor.marks[low - 1] as i64) - 1 };
    if cursor.last >= a && cursor.last <= bytes && cursor.seen <= characters {
        a = cursor.last;
        seen = cursor.seen;
    }
    var checkpoint = if cursor.end - cursor.start <= POSITION_STRIDE { cursor.end } else { low * POSITION_STRIDE };
    for i in a..bytes {
        if i == checkpoint {
            while cursor.marks.len <= low { cursor.marks.push(0); }
            cursor.marks[low] = (seen + 1) as u32;
            low++;
            checkpoint += POSITION_STRIDE;
        }
        let n = units(doc.text[i], doc.encoding);
        if n > 0 && seen + n > characters {
            cursor.last = i;
            cursor.seen = seen;
            return;
        }
        seen += n;
    }
    cursor.last = bytes;
    cursor.seen = seen;
}

// Most requests clamp out-of-bounds locations and round down to a scalar
// boundary. A color swatch instead requires a round-trippable position.
fn cached_position(doc: Document, pos: Position, cursor: PositionCursor&, exact: bool = false) -> i64 {
    if pos.line < 0 || pos.character < 0 { return -1; }
    if pos.line >= indexed_lines(doc.starts) { return if exact { -1 } else { doc.text.len }; }
    if cursor.line != pos.line {
        position_row(doc, pos.line, indexed_start(doc.text, doc.starts, pos.line), cursor);
    }
    if doc.encoding == OffsetEncoding.Utf8 {
        let clamped = hx::floor_char(doc.text, cursor.start + min(cursor.end - cursor.start, pos.character));
        if exact && clamped - cursor.start != pos.character { return -1; }
        return clamped;
    }
    seek_position(doc, cursor, cursor.end, pos.character);
    if exact && cursor.seen != pos.character { return -1; }
    cursor.last
}

fn cached_protocol_position(doc: Document, offset: i64, cursor: PositionCursor&) -> Position {
    let byte = hx::floor_char(doc.text, offset);
    if cursor.line < 0 || byte < cursor.start || byte > cursor.end {
        let line, start = row_for_byte(doc, byte);
        position_row(doc, line, start, cursor);
    }
    let end = min(byte, cursor.end);
    if doc.encoding == OffsetEncoding.Utf8 { return Position { cursor.line, end - cursor.start }; }
    seek_position(doc, cursor, end, doc.text.len);
    Position { cursor.line, cursor.seen }
}

fn cached_range(doc: Document, range: Range, cursor: PositionCursor&, exact: bool = false) -> hx::Range {
    let a = cached_position(doc, range.start, cursor, exact);
    let b = cached_position(doc, range.end, cursor, exact);
    if a < 0 || b < 0 { return hx::point(-1); }
    hx::range(min(a, b), b)
}
