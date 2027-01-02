// Port of helix-term/src/ui/text.rs. Dialog messages and command help
// are ordinary text and preserve punctuation, indentation and blank lines.
namespace tui;
import std;
import tui.widgets.paragraph;

// helix-term::ui::text::required_size estimates height from the width
// of each physical line. Paragraph::required_size instead counts the
// rows emitted by word wrapping. The two can differ on exact multiples
// and when a long word moves to the start of the next row.
fn text_required_size(text: const u8[:], limit: i64) -> i64, i64 {
    var width = 0;
    var height = 0;
    var start = 0;
    while start < text.len {
        let end = hx::line_end(text, start);
        let n = span_width(text[start..end]);
        width = max(width, min(n, limit));
        height += 1;
        if n > limit && limit > 0 { height += n/limit; }
        if end == text.len { break; }
        start = hx::next_grapheme(text, end, true);
    }
    return width, height;
}

fn plain_layout(text: const u8[:], limit: i64, rows: TextLine[>..]&) -> i64 {
    let measured = wrap_text(text, limit, false, rows);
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
    paragraph(f, a, text, rows, 0, style, []);
}
