// Inline annotations and word-boundary lookahead used by both
// the source formatter and helix-view's diagnostic line annotations.
namespace tui;
import std;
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
    leading: bool = true,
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

fn inlay_width(hints: const Inlay[:], index: i64&, pos: i64) -> i64 {
    var width = 0;
    while index < hints.len && hints[index].pos <= pos {
        if hints[index].pos == pos { width += hints[index].columns; }
        index += 1;
    }
    width
}

// DocumentFormatter's word lookahead is shared by source rows and
// diagnostic messages. An end past the hard line includes the newline or
// final EOF cell. Even a single oversized grapheme makes progress.
fn wrap_break(text: const u8[:], first: i64, end: i64, prefix: i64, available: i64,
              at_text_width: bool, max_wrap: i64, tab_width: i64, hints: const Inlay[:]) -> i64 {
    var p = first;
    var col = prefix;
    var word = first;
    var word_col = col;
    var hint = first_inlay(hints, first);
    while p <= end {
        let at = col + inlay_width(hints, hint, p);
        let after = if p == end { end+1 } else { hx::next_grapheme(text,p,true) };
        let width_here = if p == end { 1 } else { hx::grapheme_width(text,p,at,tab_width,after) };
        // At a user-specified wrap column, the selectable line ending
        // can occupy the spare cell beyond that column. At the physical
        // terminal edge the cursor instead needs a new wrapped row.
        if p == end && at_text_width && at == available { p += 1; break; }
        let boundary = p == end || !hx::char_is_word(hx::char_at(text,p));
        if at + width_here > available && p > first {
            // In DocumentFormatter a word includes its trailing
            // separator. A tab beginning inside the viewport can
            // therefore end beyond the edge. Paint its visible cells
            // here and start the next row after the tab.
            if at < available && boundary { p = after; break; }
            // A wide grapheme crossing the edge contributes to the
            // max-wrap decision before it is returned to the buffer.
            let extent = if at < available { at+width_here } else { at };
            if word > first && word < p && extent-word_col <= max_wrap { p = word; }
            break;
        }
        col = at + width_here;
        if p == end { p += 1; break; }
        p = after;
        if boundary { word = p; word_col = col; }
    }
    p
}
