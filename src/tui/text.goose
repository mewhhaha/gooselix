// Single-line spans from helix-tui/src/text.rs. Keep all clipping in
// terminal columns. Byte length is never used as a width.
namespace tui;
import std;
import core.graphemes;
import tui.buffer;

fn text_width(text: const u8[:], column: i64 = 0, tab_width: i64 = 4,
              limit: i64 = 0x7fffffffffffffff) -> i64 {
    var p = 0;
    var width = 0;
    while p < text.len && width < limit {
        if text[p] == '\n' || text[p] == '\r' { break; }
        let after = hx::next_grapheme(text, p, true);
        width += hx::grapheme_width(text, p, column+width, tab_width, after);
        p = after;
    }
    width
}

// UnicodeWidthStr for a whole span. Unlike document text, tabs, line
// breaks and other control characters take no cells.
fn span_width(text: const u8[:]) -> i64 {
    var p = 0;
    var width = 0;
    while p < text.len {
        let after = hx::next_grapheme(text, p, true);
        width += hx::unicode_span_width(text, p, after);
        p = after;
    }
    width
}

fn set_string(f: Frame&, x: i64, y: i64, text: const u8[:], limit: i64, style: Style,
              overlay: bool = false, unicode_width: bool = false) -> i64 {
    let room = min(limit, f.bounds.width - x);
    if room <= 0 || y < 0 || y >= f.bounds.height { return 0; }
    var p = 0;
    var col = 0;
    while p < text.len && col < room {
        if !unicode_width && (text[p] == '\n' || text[p] == '\r') { break; }
        let end = hx::next_grapheme(text, p, true);
        // Plain status spans use UnicodeWidthStr directly. Tabs, line
        // endings and isolated combining marks produce no terminal cell.
        let width = if unicode_width { hx::unicode_span_width(text, p, end) }
                    else { hx::grapheme_width(text, p, col, 4, end) };
        if width == 0 { p = end; continue; }
        if col + width > room { break; }
        if text[p] == '\t' {
            for j in width {
                let paint = if overlay { patch(cell_at(f, x+col+j, y).style, style) } else { style };
                put(f, x+col+j, y, " ", 1, paint);
            }
        } else {
            let paint = if overlay { patch(cell_at(f, x+col, y).style, style) } else { style };
            put(f, x+col, y, text[p..end], width, paint);
        }
        p = end;
        col += width;
    }
    col
}

fn set_right(f: Frame&, r: Rect, text: const u8[:], style: Style) -> i64 {
    let columns = min(r.width, text_width(text));
    set_string(f, right(r) - columns, r.y, text, columns, style)
}

fn set_centered(f: Frame&, r: Rect, text: const u8[:], style: Style) -> i64 {
    let columns = min(r.width, text_width(text));
    set_string(f, r.x + r.width / 2 - columns / 2, r.y, text, columns, style)
}
