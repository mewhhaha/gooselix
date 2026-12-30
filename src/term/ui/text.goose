// Port of helix-term/src/ui/text.rs. Dialog messages and command help
// are ordinary text and preserve punctuation, indentation and blank lines.
namespace tui;
import std;
import tui.widgets.paragraph;

fn plain_layout(text: const u8[:], limit: i64, rows: TextLine[>..]&) -> i64 {
    let measured = wrap_text(text,limit,false,rows);
    if limit <= 0 || measured == limit { return measured; }
    // Reserve the entire available width if any line needed reflow. This
    // keeps word wrapping stable after centering the enclosing dialog.
    for row in rows {
        if row.end < text.len && text[row.end] != '\n' && text[row.end] != '\r' {
            return limit;
        }
    }
    measured
}

fn plain_text(f: Frame&, a: Rect, text: const u8[:], rows: const TextLine[:], style: Style) {
    paragraph(f,a,text,rows,0,style,[]);
}
