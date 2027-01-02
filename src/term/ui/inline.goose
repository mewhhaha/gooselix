// Inline annotations and word-boundary lookahead used by both
// the source formatter and helix-view's diagnostic line annotations.
namespace tui;
import std;
import binary;
import core.position;
import core.chars;
import core.graphemes;
import core.line_ending;
import tui.buffer;

struct VisualLine {
    line: i64,
    part: i64,
    start: i64,
    end: i64,
    line_start: i64,
    line_end: i64,
    prefix: i64,
    marker: i64 = 0,
    leading: bool = true,
    // At a split inside virtual text, adjacent rows share a byte gap.
    // These two indices disambiguate their slices of the inline layers.
    hint_start: i64 = -1,
    hint_end: i64 = -1,
}

fn last_part(row: VisualLine) -> bool { row.end > row.line_end }
fn in_row(row: VisualLine, pos: i64) -> bool { pos >= row.start && pos < row.end }

fn first_inlay(hints: const Inlay[:], pos: i64) -> i64 {
    var lo = 0;
    var hi = hints.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if hints[mid].pos < pos { lo = mid + 1; } else { hi = mid; }
    }
    lo
}

fn row_hints(hints: const Inlay[:], row: VisualLine) -> i64 {
    if row.hint_start >= 0 { row.hint_start } else { first_inlay(hints, row.start) }
}

fn has_hint_break(hints: const Inlay[:]) -> bool {
    for hint in hints { if hint.newline { return true; } }
    false
}

fn hint_width(hint: Inlay, column: i64, tab_width: i64) -> i64 {
    if hint.tab { max(1, tab_width)-column%max(1, tab_width) } else { hint.columns }
}

fn inlay_width(hints: const Inlay[:], index: i64&, pos: i64, column: i64 = 0,
               tab_width: i64 = 4) -> i64 {
    var width = 0;
    while index < hints.len && hints[index].pos <= pos {
        if hints[index].pos == pos && hints[index].kind != InlayKind.JumpLabel {
            width += hint_width(hints[index], column+width, tab_width);
        }
        index += 1;
    }
    width
}

// after_hints is immediately past all annotations at this position.
// A replacement occupies the source grapheme's cells, even when its
// displayed width differs from the original text's.
fn source_width(text: const u8[:], pos: i64, col: i64, tab_width: i64, next: i64,
                hints: const Inlay[:], after_hints: i64) -> i64 {
    if after_hints > 0 {
        let last = hints[after_hints-1];
        if last.pos == pos && last.kind == InlayKind.JumpLabel { return hint_width(last, col, tab_width); }
    }
    hx::grapheme_width(text, pos, col, tab_width, next)
}

// DocumentFormatter's word lookahead is shared by source rows and
// diagnostic messages. An end past the hard line includes the newline or
// final EOF cell. Even a single oversized grapheme makes progress.
fn wrap_break(text: const u8[:], first: i64, end: i64, prefix: i64, available: i64,
              at_text_width: bool, max_wrap: i64, tab_width: i64, hints: const Inlay[:]) -> i64 {
    let next, _, _ = wrap_gap(text, first, end, prefix, available, at_text_width, max_wrap, tab_width,
                          hints, first_inlay(hints, first));
    next
}

// When a row is all single-cell ASCII, only the word touching
// the right edge can cause a different break. Inspect at most max_wrap
// letters and the separator before them. Keep the scalar path for tabs,
// combining marks, inlays and a partially filled final row.
fn plain_break(text: const u8[:], first: i64, edge: i64, end: i64,
               at_text_width: bool, max_wrap: i64) -> i64 {
    if edge < text.len && text[edge] >= 128 { return -1; }
    var p = first;
    while p < edge - 8 {
        if !hx::plain_cells(binary::u64le(text, p)) { return -1; }
        p += 8;
    }
    if !hx::plain_cells(binary::u64le(text, edge - 8)) { return -1; }
    if edge == end && at_text_width { return end + 1; }
    let earliest = max(first + 1, edge - max_wrap);
    var word = edge;
    while word >= earliest {
        if hx::cell_kinds[text[word - 1]] & hx::CELL_WORD == 0 { return word; }
        word--;
    }
    edge
}

// The same rules as below for a row without inline text. Decode each scalar
// once and look up its cell, except where clusters need more context.
fn cell_break(text: const u8[:], first: i64, end: i64, prefix: i64, available: i64,
              at_text_width: bool, max_wrap: i64, tab_width: i64) -> i64, i64 {
    var p = first;
    var col = prefix;
    var word = first;
    var word_col = col;
    var kind, size = hx::cell_kind(text, p);
    while p < end {
        var after = p+size;
        var width = kind&hx::CELL_WIDTH;
        var boundary = kind&hx::CELL_WORD == 0;
        let next, next_size = hx::cell_kind(text, after);
        let alone = kind&next&hx::CELL_ALONE != 0;
        if !alone {
            let cell = hx::display_cell(text, p, col, tab_width);
            after = cell.after;
            width = cell.width;
            boundary = !cell.word;
        }
        if col+width > available && p > first {
            if col < available && boundary { return after, after; }
            let extent = if col < available { col+width } else { col };
            if word > first && word < p && extent-word_col <= max_wrap { return word, after; }
            return p, after;
        }
        col += width;
        p = after;
        if boundary { word = p; word_col = col; }
        if alone { kind = next; size = next_size; }
        else { kind, size = hx::cell_kind(text, p); }
    }
    // The line ending takes a cell of its own.
    if p == end && end > first && col >= available && !(at_text_width && col == available) {
        if word > first && word < end && col-word_col <= max_wrap { return word, end+1; }
        return end, end+1;
    }
    p = max(p, end+1);
    return p, p;
}

// Return the next source gap, hint index and end of the lookahead.
// An edit inside the lookahead can move a word onto the previous row.
fn wrap_gap(text: const u8[:], first: i64, end: i64, prefix: i64, available: i64,
            at_text_width: bool, max_wrap: i64, tab_width: i64, hints: const Inlay[:],
            initial: i64) -> i64, i64, i64 {
    hx::prepare_cells();
    let room = available - prefix;
    if room >= 8 && room <= end - first && (initial >= hints.len || hints[initial].pos > first + room) {
        let stop = plain_break(text, first, first + room, end, at_text_width, max_wrap);
        if stop >= 0 { return stop, initial, first + room; }
    }
    if initial >= hints.len || hints[initial].pos > end {
        let stop, looked = cell_break(text, first, end, prefix, available, at_text_width, max_wrap, tab_width);
        return stop, initial, looked;
    }
    var p = first;
    var col = prefix;
    var hint = initial;
    var word = first;
    var word_col = col;
    var word_hint = hint;
    while p <= end {
        while hint < hints.len && hints[hint].pos < p { hint += 1; }
        let virtual = hint < hints.len && hints[hint].pos == p;
        let ending = if virtual { hints[hint].newline } else { p == end };
        var after = end+1;
        var width_here = 1;
        var boundary = true;
        if virtual {
            if hints[hint].kind != InlayKind.JumpLabel { after = p; }
            else if !ending { after = hx::next_grapheme(text, p, true); }
            width_here = hint_width(hints[hint], col, tab_width);
            boundary = !hints[hint].word;
        } else if !ending {
            let cell = hx::display_cell(text, p, col, tab_width);
            after = cell.after;
            width_here = cell.width;
            boundary = !cell.word;
        }
        // At a user-specified wrap column, the selectable line ending
        // can occupy the spare cell beyond that column.
        if !(ending && at_text_width && col == available) && col+width_here > available &&
           (p > first || hint > initial) {
            // A word includes its trailing separator. A tab beginning
            // inside the viewport can therefore end beyond the edge.
            if col < available && boundary {
                if virtual { hint += 1; }
                return after, hint, after;
            }
            // Count a wide grapheme crossing the edge before deciding
            // whether the word should start on the next visual row.
            let extent = if col < available { col+width_here } else { col };
            if (word > first || word_hint > initial) && (word < p || word_hint < hint) &&
               extent-word_col <= max_wrap { return word, word_hint, after; }
            return p, hint, after;
        }
        col += width_here;
        p = after;
        if virtual { hint += 1; }
        if ending { break; }
        if boundary { word = p; word_col = col; word_hint = hint; }
    }
    return p, hint, p;
}
