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

// Most requests clamp out-of-bounds locations and round down to a scalar
// boundary. A color swatch instead requires a round-trippable position.
fn cached_position(doc: Document, pos: Position, cursor: PositionCursor&, exact: bool = false) -> i64 {
    if pos.line < 0 || pos.character < 0 { return -1; }
    if pos.line >= indexed_lines(doc.starts) { return if exact { -1 } else { doc.text.len }; }
    if cursor.line != pos.line {
        cursor.line = pos.line;
        cursor.start = indexed_start(doc.text, doc.starts, pos.line);
        cursor.end = line_end(doc, pos.line);
        cursor.last = cursor.start;
        cursor.seen = 0;
    }
    let start = cursor.start;
    let end = cursor.end;
    if doc.encoding == OffsetEncoding.Utf8 {
        let clamped = hx::floor_char(doc.text, start + min(end - start, pos.character));
        if exact && clamped - start != pos.character { return -1; }
        return clamped;
    }

    // Only checkpoints strictly inside the line belong to it. A +1 bias
    // distinguishes initialized counts from holes in the sparse index.
    let first = start / POSITION_STRIDE + 1;
    var low = first;
    var high = min(cursor.marks.len, (end + POSITION_STRIDE - 1) / POSITION_STRIDE);
    while low < high {
        let mid = (low + high) / 2;
        let n = cursor.marks[mid] as i64;
        if n == 0 || n - 1 > pos.character { high = mid; }
        else { low = mid + 1; }
    }
    var a = if low == first { start } else { (low - 1) * POSITION_STRIDE };
    var seen = if low == first { 0 } else { (cursor.marks[low - 1] as i64) - 1 };
    if cursor.last >= a && cursor.seen <= pos.character {
        a = cursor.last;
        seen = cursor.seen;
    }
    var checkpoint = if end - start <= POSITION_STRIDE { end } else { low * POSITION_STRIDE };
    for i in a..end {
        if i == checkpoint {
            while cursor.marks.len <= low { cursor.marks.push(0); }
            cursor.marks[low] = (seen + 1) as u32;
            low++;
            checkpoint += POSITION_STRIDE;
        }
        let n = units(doc.text[i], doc.encoding);
        if n > 0 && seen + n > pos.character {
            cursor.last = i;
            cursor.seen = seen;
            if exact && seen != pos.character { return -1; }
            return i;
        }
        seen += n;
    }
    cursor.last = end;
    cursor.seen = seen;
    if exact && seen != pos.character { return -1; }
    end
}

fn cached_range(doc: Document, range: Range, cursor: PositionCursor&, exact: bool = false) -> hx::Range {
    let a = cached_position(doc, range.start, cursor, exact);
    let b = cached_position(doc, range.end, cursor, exact);
    if a < 0 || b < 0 { return hx::point(-1); }
    hx::range(min(a, b), b)
}
