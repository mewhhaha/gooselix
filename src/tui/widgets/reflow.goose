// Port of helix-tui/src/widgets/reflow.rs. Store byte ranges instead of
// copies. Ordinary spaces are breakable, NBSP and narrow NBSP stay intact.
namespace tui;
import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import tui.text;

fn item_lines(text: const u8[:], rows: TextLine[>..]&) {
    rows.clear();
    var start = 0;
    while start < text.len {
        let end = hx::line_end(text, start);
        rows.push(TextLine { start: start, end: end, .. });
        if end == text.len { break; }
        start = hx::next_grapheme(text, end);
    }
}

fn blank_symbol(text: const u8[:], p: i64, next: i64) -> bool {
    var at = p;
    while at < next {
        if !hx::char_is_space(hx::char_at(text, at)) { return false; }
        at = hx::next_char(text, at);
    }
    true
}

fn breakable(text: const u8[:], p: i64, next: i64) -> bool {
    let ch = hx::char_at(text, p);
    ch != 0xa0 && ch != 0x202f && blank_symbol(text, p, next)
}

// WordWrapper. Only the blanks of the symbols that did not fit are dropped
// at a wrap. Those after them start the next row, which stays empty if the
// line ends there. Text has no row after its last line break.
// Widgets measure with UnicodeWidthStr. Tabs that were not expanded before
// and other control characters take no cell and are not drawn.
fn wrap_text(text: const u8[:], width: i64, trim_leading: bool, rows: TextLine[>..]&,
             max_rows: i64 = 0x7fffffffffffffff) -> i64 {
    rows.clear();
    if width <= 0 || max_rows <= 0 { return 0; }
    var widest = 0;
    var start = 0;
    var p = 0;
    var line_end = hx::line_end(text, 0);
    var wrapped = false;
    while wrapped || p < text.len {
        wrapped = false;
        var col = if start < p { hx::unicode_span_width(text, start, p) } else { 0 };
        var word_end = start;
        var word_width = 0;
        var blank = false;
        var next = p;
        while p < line_end {
            next = hx::next_grapheme(text, p, true);
            let w = hx::unicode_span_width(text, p, next);
            let space = breakable(text, p, next);
            if w > width || (trim_leading && space && col == 0) {
                if start == p { start = next; word_end = next; }
                p = next;
                continue;
            }
            if space && !blank { word_end = p; word_width = col; }
            col += w;
            if col > width { wrapped = true; break; }
            blank = space;
            p = next;
        }
        var stop = p;
        if wrapped {
            // A row without a word break ends at the edge.
            if word_end > start { stop = word_end; col = word_width; } else { col = width; }
        } else if blank { stop = word_end; col = word_width; }
        rows.push(TextLine { start: start, end: stop, width: col });
        widest = max(widest, col);
        if rows.len == max_rows { return widest; }
        if wrapped {
            start = stop;
            while start < next {
                let past = hx::next_grapheme(text, start, true);
                if !blank_symbol(text, start, past) { break; }
                start = past;
            }
            p = next;
        } else if p < text.len {
            p = hx::next_grapheme(text, p, true);
            start = p;
            line_end = hx::line_end(text, p);
        }
    }
    widest
}
