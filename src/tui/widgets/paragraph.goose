// Port of helix-tui/src/widgets/paragraph.rs. Text ranges and style spans
// are byte offsets in the same string, including across wrapped lines.
namespace tui;
import std;
import tui.widgets.reflow;
import term.ui.text_decorations;

fn paragraph(f: Frame&, a: Rect, text: const u8[:], rows: const TextLine[:],
             offset: i64, base: Style, spans: const Highlight[:]) {
    if area(a) == 0 { return; }
    let first = clamp(offset, 0, rows.len);
    var overlay = OverlayCursor {};
    for index in first..min(first + a.height, rows.len) {
        let row = rows[index];
        let y = a.y + index - first;
        if spans.len == 0 {
            let _ = set_string(f, a.x, y, text[row.start..row.end], a.width, base, false, true);
            continue;
        }
        var p = row.start;
        var col = 0;
        while p < row.end && col < a.width {
            let end = hx::next_grapheme(text, p, true);
            let width = hx::unicode_span_width(text, p, end);
            if col + width > a.width { break; }
            if width > 0 { put(f, a.x + col, y, text[p..end], width, patch(base, overlay_at(overlay, spans, p))); }
            col += width;
            p = end;
        }
    }
}
