// Single-line spans from helix-tui/src/text.rs. Keep all clipping in
// terminal columns. Byte length is never used as a width.
namespace tui;
import std;
import core.graphemes;
import tui.buffer;

fn text_width(text: const u8[:], column: i64 = 0, tab_width: i64 = 4) -> i64 {
    var p = 0;
    var width = 0;
    while p < text.len {
        if text[p] == '\n' || text[p] == '\r' { break; }
        let after = hx::next_grapheme(text,p,true);
        width += hx::grapheme_width(text, p, column+width, tab_width,after);
        p = after;
    }
    width
}

fn set_string(f: Frame&, x: i64, y: i64, text: const u8[:], limit: i64, style: Style,
              overlay: bool = false) -> i64 {
    let room = min(limit, f.bounds.width - x);
    if room <= 0 || y < 0 || y >= f.bounds.height { return 0; }
    var p = 0;
    var col = 0;
    while p < text.len && col < room {
        if text[p] == '\n' || text[p] == '\r' { break; }
        let end = hx::next_grapheme(text,p,true);
        let width = hx::grapheme_width(text, p, col, 4,end);
        if col + width > room { break; }
        if text[p] == '\t' {
            for j in width {
                let paint = if overlay { patch(cell_at(f,x+col+j,y).style,style) } else { style };
                put(f,x+col+j,y," ",1,paint);
            }
        } else {
            let paint = if overlay { patch(cell_at(f,x+col,y).style,style) } else { style };
            put(f,x+col,y,text[p..end],width,paint);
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
