// Port of helix-core/src/graphemes.rs. Extended grapheme clusters implement
// UAX #29, Unicode 17.0. All movement functions use UTF-8 byte gap indices.
namespace hx;

import std;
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

// GB12/GB13. Only an odd-length run of preceding regional indicators
// prevents a break, even if a query starts in the middle of a flag.
fn odd_ri_before(text: const u8[:], pos: i64) -> bool {
    var p = pos;
    var odd = false;
    while p > 0 {
        p = prev_char(text, p);
        let ch = char_at(text, p);
        if ch < 0x1F1E6 || ch > 0x1F1FF { break; }
        odd = !odd;
    }
    return odd;
}

fn is_grapheme_boundary(text: const u8[:], pos: i64) -> bool {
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
    // GB9, GB9a, GB9b, GB9c.
    if b == ucd::GCB_EXTEND || b == ucd::GCB_ZWJ || b == ucd::GCB_SPACINGMARK ||
       a == ucd::GCB_PREPEND { return false; }
    if ((after >> 4) & 3) == ucd::INCB_CONSONANT && indic_conjunct_before(text, pos) { return false; }
    if a == ucd::GCB_ZWJ && (after & 64) != 0 && pictograph_before(text, left) { return false; }
    if a == ucd::GCB_REGIONAL_INDICATOR && b == ucd::GCB_REGIONAL_INDICATOR {
        return !odd_ri_before(text, pos);
    }
    return true;
}

fn next_grapheme(text: const u8[:], pos: i64) -> i64 {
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
    while p < text.len && !is_grapheme_boundary(text, p) { p = next_char(text, p); }
    return p;
}

fn prev_grapheme(text: const u8[:], pos: i64) -> i64 {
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
    while p > 0 && !is_grapheme_boundary(text, p) { p = prev_char(text, p); }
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

fn offset_graphemes(text: const u8[:], pos: i64, delta: i64) -> i64 {
    var p = clamp(pos, 0, text.len);
    var n = delta;
    while n > 0 && p < text.len { p = next_grapheme(text, p); n -= 1; }
    while n < 0 && p > 0 { p = prev_grapheme(text, p); n += 1; }
    return p;
}

// Helix pins unicode-width 0.1.12. This version sums scalar widths and
// honours emoji presentation sequences. A cluster with zero width still
// occupies an editable cell. ASCII and line endings always occupy one.
fn grapheme_width(text: const u8[:], pos: i64, col: i64, tab_width: i64) -> i64 {
    if pos < 0 || pos >= text.len { return 1; }
    if text[pos] == '\t' { return tab_width_at(col, tab_width); }
    if text[pos] < 128 { return 1; }
    let end = next_grapheme(text, pos);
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
    return max(1, width);
}
