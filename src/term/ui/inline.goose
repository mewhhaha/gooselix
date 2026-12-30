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
    if row.hint_start >= 0 { row.hint_start } else { first_inlay(hints,row.start) }
}

fn has_hint_break(hints: const Inlay[:]) -> bool {
    for hint in hints { if hint.newline { return true; } }
    false
}

fn hint_width(hint: Inlay, column: i64, tab_width: i64) -> i64 {
    if hint.tab { max(1,tab_width)-column%max(1,tab_width) } else { hint.columns }
}

fn inlay_width(hints: const Inlay[:], index: i64&, pos: i64, column: i64 = 0,
               tab_width: i64 = 4) -> i64 {
    var width = 0;
    while index < hints.len && hints[index].pos <= pos {
        if hints[index].pos == pos && hints[index].kind != JUMP_LABEL {
            width += hint_width(hints[index],column+width,tab_width);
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
        if last.pos == pos && last.kind == JUMP_LABEL { return hint_width(last,col,tab_width); }
    }
    hx::grapheme_width(text,pos,col,tab_width,next)
}

// DocumentFormatter's word lookahead is shared by source rows and
// diagnostic messages. An end past the hard line includes the newline or
// final EOF cell. Even a single oversized grapheme makes progress.
fn wrap_break(text: const u8[:], first: i64, end: i64, prefix: i64, available: i64,
              at_text_width: bool, max_wrap: i64, tab_width: i64, hints: const Inlay[:]) -> i64 {
    let next,_ = wrap_gap(text,first,end,prefix,available,at_text_width,max_wrap,tab_width,
                          hints,first_inlay(hints,first));
    next
}

fn wrap_gap(text: const u8[:], first: i64, end: i64, prefix: i64, available: i64,
            at_text_width: bool, max_wrap: i64, tab_width: i64, hints: const Inlay[:],
            initial: i64) -> i64,i64 {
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
        let after = if virtual && hints[hint].kind != JUMP_LABEL { p }
                    else if ending { end+1 } else { hx::next_grapheme(text,p,true) };
        let width_here = if virtual { hint_width(hints[hint],col,tab_width) }
                         else if ending { 1 } else { hx::grapheme_width(text,p,col,tab_width,after) };
        let boundary = if virtual { !hints[hint].word }
                       else { ending || !hx::char_is_word(hx::char_at(text,p)) };
        // At a user-specified wrap column, the selectable line ending
        // can occupy the spare cell beyond that column.
        if !(ending && at_text_width && col == available) && col+width_here > available &&
           (p > first || hint > initial) {
            // A word includes its trailing separator. A tab beginning
            // inside the viewport can therefore end beyond the edge.
            if col < available && boundary {
                if virtual { hint += 1; }
                return after,hint;
            }
            // Count a wide grapheme crossing the edge before deciding
            // whether the word should start on the next visual row.
            let extent = if col < available { col+width_here } else { col };
            if (word > first || word_hint > initial) && (word < p || word_hint < hint) &&
               extent-word_col <= max_wrap { return word,word_hint; }
            break;
        }
        col += width_here;
        p = after;
        if virtual { hint += 1; }
        if ending { break; }
        if boundary { word = p; word_col = col; word_hint = hint; }
    }
    return p,hint;
}
