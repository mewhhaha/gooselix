// Port of helix-core/src/graphemes.rs. Extended grapheme clusters implement
// UAX #29, Unicode 17.0. All movement functions use UTF-8 byte gap indices.
namespace hx;

import std;
import binary;
import core.chars;
import core.unicode_tables;

fn tab_width_at(col: i64, tab_width: i64) -> i64 {
    let width = max(tab_width, 1);
    return width - col % width;
}

fn grapheme_attrs(ch: i64) -> i64 {
    if ch >= 128 { return unicode_attrs(ch); }
    if ch == '\r' { return ucd::GCB_CR; }
    if ch == '\n' { return ucd::GCB_LF; }
    if ch < 32 || ch == 127 { return ucd::GCB_CONTROL; }
    return ucd::GCB_OTHER;
}

// GB9c. The Indic linker must itself be preceded by a consonant, allowing
// any intervening sequence of InCB=Extend or InCB=Linker.
fn indic_conjunct_before(text: const u8[:], pos: i64) -> bool {
    var p = pos;
    var linker = false;
    while p > 0 {
        p = prev_char(text, p);
        let incb = (unicode_attrs(char_at(text, p)) >> 4) & 3;
        if incb == ucd::INCB_LINKER { linker = true; }
        else if incb != ucd::INCB_EXTEND { return linker && incb == ucd::INCB_CONSONANT; }
    }
    return false;
}

// GB11. The ZWJ is the scalar at zwj, not part of the lookbehind.
fn pictograph_before(text: const u8[:], zwj: i64) -> bool {
    var p = zwj;
    while p > 0 {
        p = prev_char(text, p);
        let attrs = grapheme_attrs(char_at(text, p));
        if (attrs & 15) != ucd::GCB_EXTEND { return (attrs & 64) != 0; }
    }
    return false;
}

fn regional_indicator(text: const u8[:], pos: i64) -> bool {
    // U+1F1E6 through U+1F1FF share the first three UTF-8 bytes.
    return pos >= 0 && pos+4 <= text.len && text[pos] == 0xF0 && text[pos+1] == 0x9F &&
           text[pos+2] == 0x87 && text[pos+3] >= 0xA6 && text[pos+3] <= 0xBF;
}

// GB12/GB13. A known boundary in an RI run is preceded by an even
// number of RIs. A random position must scan back to the start.
fn odd_ri_before(text: const u8[:], pos: i64, origin: i64 = 0) -> bool {
    var p = pos;
    while p >= origin+4 && regional_indicator(text,p-4) { p -= 4; }
    return ((pos-p) & 4) != 0;
}

fn is_grapheme_boundary(text: const u8[:], pos: i64, origin: i64 = 0, extended: bool = true) -> bool {
    if pos <= 0 || pos >= text.len { return pos == 0 || pos == text.len; }
    if text[pos] < 128 && text[pos - 1] < 128 {
        return text[pos - 1] != '\r' || text[pos] != '\n';
    }
    if floor_char(text, pos) != pos { return false; }
    let left = prev_char(text, pos);
    let before = grapheme_attrs(char_at(text, left));
    let after = grapheme_attrs(char_at(text, pos));
    let a = before & 15;
    let b = after & 15;

    // GB3–GB5. Controls force a boundary except inside CRLF.
    if a == ucd::GCB_CR && b == ucd::GCB_LF { return false; }
    if (a >= ucd::GCB_CR && a <= ucd::GCB_CONTROL) ||
       (b >= ucd::GCB_CR && b <= ucd::GCB_CONTROL) { return true; }
    // GB6–GB8. Composing Hangul syllables.
    if a == ucd::GCB_L && (b == ucd::GCB_L || b == ucd::GCB_V ||
                           b == ucd::GCB_LV || b == ucd::GCB_LVT) { return false; }
    if (a == ucd::GCB_LV || a == ucd::GCB_V) && (b == ucd::GCB_V || b == ucd::GCB_T) { return false; }
    if (a == ucd::GCB_LVT || a == ucd::GCB_T) && b == ucd::GCB_T { return false; }
    // Prompt editing uses the legacy segmentation mode of GraphemeCursor.
    // GB9a, GB9b and GB9c apply only to extended grapheme clusters.
    if b == ucd::GCB_EXTEND || b == ucd::GCB_ZWJ { return false; }
    if extended {
        if b == ucd::GCB_SPACINGMARK || a == ucd::GCB_PREPEND { return false; }
        if ((after >> 4) & 3) == ucd::INCB_CONSONANT && indic_conjunct_before(text, pos) { return false; }
    }
    if a == ucd::GCB_ZWJ && (after & 64) != 0 && pictograph_before(text, left) { return false; }
    if a == ucd::GCB_REGIONAL_INDICATOR && b == ucd::GCB_REGIONAL_INDICATOR {
        return !odd_ri_before(text, pos, origin);
    }
    return true;
}

fn next_grapheme(text: const u8[:], pos: i64, aligned: bool = false, extended: bool = true) -> i64 {
    if pos < 0 { return 0; }
    if pos >= text.len { return text.len; }
    if text[pos] < 128 {
        if pos + 1 == text.len { return pos + 1; }
        if text[pos + 1] < 128 {
            if text[pos] == '\r' && text[pos + 1] == '\n' { return pos + 2; }
            return pos + 1;
        }
    }
    var p = next_char(text, floor_char(text, pos));
    let origin = if aligned { pos } else { 0 };
    while p < text.len && !is_grapheme_boundary(text,p,origin,extended) { p = next_char(text, p); }
    return p;
}

fn prev_grapheme(text: const u8[:], pos: i64, aligned: bool = false, extended: bool = true) -> i64 {
    if pos <= 0 { return 0; }
    if pos > text.len { return text.len; }
    if text[pos - 1] < 128 {
        if pos == 1 { return 0; }
        if text[pos - 2] < 128 {
            if text[pos - 1] == '\n' && text[pos - 2] == '\r' { return pos - 2; }
            return pos - 1;
        }
    }
    var p = prev_char(text, pos);
    let origin = if aligned && pos >= 8 && regional_indicator(text,pos) &&
                    regional_indicator(text,pos-4) { pos-8 } else { 0 };
    while p > 0 && !is_grapheme_boundary(text,p,origin,extended) { p = prev_char(text, p); }
    return p;
}

fn floor_grapheme(text: const u8[:], pos: i64) -> i64 {
    let p = clamp(pos, 0, text.len);
    if is_grapheme_boundary(text, p) { return p; }
    return prev_grapheme(text, p);
}

fn ceil_grapheme(text: const u8[:], pos: i64) -> i64 {
    let p = clamp(pos, 0, text.len);
    if is_grapheme_boundary(text, p) { return p; }
    return next_grapheme(text, p);
}

fn offset_graphemes(text: const u8[:], pos: i64, delta: i64, aligned: bool = false) -> i64 {
    var p = clamp(pos, 0, text.len);
    var n = delta;
    while n > 0 && p < text.len { p = next_grapheme(text,p,aligned || n != delta); n -= 1; }
    while n < 0 && p > 0 { p = prev_grapheme(text,p,aligned || n != delta); n += 1; }
    return p;
}

// Helix's batched GraphemeBoundaryCursor. Adjacent endpoints often lie
// in the same cluster. Restart at sparse or out-of-order positions.
struct GraphemeBoundaryCursor {
    previous: i64 = 0,
    current: i64 = 0,
    ri_first: i64 = -1,
    ri_last: i64 = -1,
}

// A reversed or overlapping selection can revisit the same RI run
// thousands of times. Every RI occupies four bytes. Remember the first
// and last verified RI starts so GB12/GB13 need no repeated lookbehind.
fn batch_floor(text: const u8[:], state: GraphemeBoundaryCursor&, pos: i64) -> i64 {
    let at = floor_char(text,pos);
    if !regional_indicator(text,at) || !regional_indicator(text,at-4) {
        return floor_grapheme(text,at);
    }
    if at < state.ri_first || at > state.ri_last {
        var first = at-4;
        while first != state.ri_last && regional_indicator(text,first-4) { first -= 4; }
        if first != state.ri_last { state.ri_first = first; }
        state.ri_last = at;
    }
    let start = at-((at-state.ri_first)&4);
    // GB9b can attach Prepend scalars to the first pair only.
    if start == state.ri_first { return floor_grapheme(text,start); }
    return start;
}

fn boundary_bounds(text: const u8[:], state: GraphemeBoundaryCursor&, pos: i64) -> i64, i64 {
    let p = clamp(pos,0,text.len);
    if p == state.current || p == state.previous { return p,p; }
    if p == 0 || p == text.len || (text[p] < 128 && text[p-1] < 128 &&
       (text[p-1] != '\r' || text[p] != '\n')) {
        state.current = p;
        state.previous = p;
    } else if p < state.previous || p > state.current + 256 {
        state.current = batch_floor(text,state,p);
        state.previous = state.current;
    }
    while state.current < p {
        state.previous = state.current;
        state.current = next_grapheme(text,state.previous,true);
    }
    if p == state.current || p == state.previous { return p,p; }
    return state.previous,state.current;
}

fn boundary_previous(text: const u8[:], state: GraphemeBoundaryCursor&, pos: i64) -> i64 {
    let start,_ = boundary_bounds(text,state,pos);
    if start < pos || start <= 0 { return start; }
    if state.previous < start { return state.previous; }
    state.current = start;
    state.previous = prev_grapheme(text,start,true);
    return state.previous;
}

fn boundary_next(text: const u8[:], state: GraphemeBoundaryCursor&, pos: i64) -> i64 {
    let _,end = boundary_bounds(text,state,pos);
    if end > pos { return end; }
    if state.current == pos && pos < text.len {
        state.previous = pos;
        state.current = next_grapheme(text,pos,true);
    }
    return state.current;
}

// Helix pins unicode-width 0.1.12. This version sums scalar widths and
// honours emoji presentation sequences. A cluster with zero width still
// occupies an editable cell. ASCII and line endings always occupy one.
// The formatter needs three facts about each source grapheme. Share
// decoding and property lookups for the common single-scalar case.
// Two GCB=Other scalars break unless GB9c requires more context.
struct DisplayCell {
    after: i64, width: i64, word: bool,
}

inline fn single_scalar_after(text: const u8[:], next: i64, attr: i64) -> bool {
    if (attr&15) != ucd::GCB_OTHER { return false; }
    if next == text.len || text[next] < 128 { return true; }
    let right = unicode_attrs(char_at(text,next));
    (right&15) == ucd::GCB_OTHER && ((right>>4)&3) != ucd::INCB_CONSONANT
}

inline fn display_cell(text: const u8[:], pos: i64, column: i64, tab_width: i64,
                       aligned: bool = true) -> DisplayCell {
    let first = text[pos];
    if first < 128 && (pos+1 == text.len || text[pos+1] < 128) {
        let after = if first == '\r' && pos+1 < text.len && text[pos+1] == '\n' { pos+2 } else { pos+1 };
        return DisplayCell { after, if first == '\t' { tab_width_at(column,tab_width) } else { 1 }, char_is_word(first) };
    }
    let ch,next = decode_char(text,pos);
    let attr = unicode_attrs(ch);
    if (first&192) != 128 && single_scalar_after(text,next,attr) {
        let category = (attr>>16)&31;
        let word = ch == '_' || (attr&128) != 0 || (category >= 9 && category <= 11);
        return DisplayCell { next, max(1,(attr>>13)&3), word };
    }
    let after = next_grapheme(text,pos,aligned);
    DisplayCell { after, grapheme_width(text,pos,column,tab_width,after), char_is_word(ch) }
}

// Wrapping visits every scalar of a long line. One byte per scalar of the
// first two planes holds its width, whether it belongs to a word and
// whether it forms a cluster of its own beside another scalar like it. All
// others, tabs, and the start of a CRLF have no such bit.
const CELL_WIDTH = 3;
const CELL_WORD = 4;
const CELL_ALONE = 8;
const CELL_KNOWN = 16;
const CELL_KINDS = 131072;
// Zero until the first use of a scalar.
let cell_kinds: u8[CELL_KINDS] = [0;CELL_KINDS];

// The lookups of single bytes need their kinds at once.
fn prepare_cells() {
    if cell_kinds[0] != 0 { return; }
    for ch in 256 { let _ = look_up_cell(ch); }
}

fn look_up_cell(ch: i64) -> i64 {
    let kind = scalar_cell(ch) | CELL_KNOWN;
    cell_kinds[ch] = kind as u8;
    kind
}

inline fn known_cell(ch: i64) -> i64 {
    let kind: i64 = cell_kinds[ch];
    if kind != 0 { kind } else { look_up_cell(ch) }
}

fn scalar_cell(ch: i64) -> i64 {
    if ch < 128 {
        if ch == '\t' || ch == '\r' { return 0; }
        return 1 | (if char_is_word(ch) { CELL_WORD } else { 0 }) | CELL_ALONE;
    }
    if ch >= 0xD800 && ch <= 0xDFFF { return 0; }
    let attr = unicode_attrs(ch);
    if (attr&15) != ucd::GCB_OTHER || ((attr>>4)&3) == ucd::INCB_CONSONANT { return 0; }
    let category = (attr>>16)&31;
    let word = (attr&128) != 0 || (category >= 9 && category <= 11);
    max(1,(attr>>13)&3) | (if word { CELL_WORD } else { 0 }) | CELL_ALONE
}

// The kind and length of a scalar. Malformed bytes have kind zero. The end
// of the text never joins a cluster.
inline fn cell_kind(text: const u8[:], pos: i64) -> i64, i64 {
    if pos >= text.len { return CELL_ALONE,0; }
    let b: i64 = text[pos];
    if b < 128 { return cell_kinds[b],1; }
    if b < 0xE0 || b >= 0xF0 || pos+4 > text.len { return rare_cell_kind(text,pos); }
    let word: i64 = binary::u32le(text,pos);
    let ch = ((word&15) << 12) | ((word >> 2)&0xFC0) | ((word >> 16)&63);
    if (word&0xC0C000) == 0x808000 && ch >= 0x800 { return known_cell(ch),3; }
    return 0,1;
}

fn rare_cell_kind(text: const u8[:], pos: i64) -> i64, i64 {
    if text[pos] == 0xF0 && pos+4 <= text.len {
        let word: i64 = binary::u32le(text,pos);
        let ch = ((word << 4)&0x3F000) | ((word >> 10)&0xFC0) | (word >> 24)&63;
        if (word&0xC0C0C000) == 0x80808000 && ch >= 65536 && ch < CELL_KINDS { return known_cell(ch),4; }
    }
    if text[pos] >= 0xC2 && text[pos] < 0xE0 && pos+1 < text.len && (text[pos+1]&192) == 128 {
        return known_cell(((text[pos] as i64)&31) << 6 | (text[pos+1] as i64)&63),2;
    }
    let ch,after = decode_char(text,pos);
    if after == pos+1 { return 0,1; }
    return if ch < CELL_KINDS { known_cell(ch) } else { scalar_cell(ch) },after-pos;
}

fn grapheme_width(text: const u8[:], pos: i64, col: i64, tab_width: i64, after: i64 = -1) -> i64 {
    if pos < 0 || pos >= text.len { return 1; }
    if text[pos] == '\t' { return tab_width_at(col, tab_width); }
    if text[pos] < 128 { return 1; }
    let end = if after > pos && after <= text.len { after } else { next_grapheme(text,pos) };
    return max(1,unicode_span_width(text,pos,end));
}

// Raw UnicodeWidthStr::width is also used for prompt windows. A leading
// combining mark alone may have width zero there.
fn unicode_span_width(text: const u8[:], pos: i64, end: i64) -> i64 {
    var p = pos;
    var width = 0;
    while p < end {
        let ch, following = decode_char(text, p);
        let attr = unicode_attrs(ch);
        if (attr & 32768) != 0 && following < end && char_at(text, following) == 0xFE0F {
            width += 2;
        } else {
            width += (attr >> 13) & 3;
        }
        p = following;
    }
    return width;
}
