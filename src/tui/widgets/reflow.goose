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

fn breakable(text: const u8[:], p: i64) -> bool {
    let ch = hx::char_at(text, p);
    ch != 0xa0 && ch != 0x202f && hx::char_is_space(ch)
}

// Widgets measure with UnicodeWidthStr. Tabs that were not expanded before
// and other control characters take no cell and are not drawn.
fn wrap_text(text: const u8[:], width: i64, trim_leading: bool, rows: TextLine[>..]&,
             max_wrap: i64 = -1, max_rows: i64 = 0x7fffffffffffffff) -> i64 {
    rows.clear();
    if width <= 0 || max_rows <= 0 { return 0; }
    var widest = 0;
    var p = 0;
    var trim_next = trim_leading;
    while p < text.len {
        let end = hx::line_end(text, p);
        loop {
            if trim_next {
                while p < end && breakable(text, p) { p = hx::next_grapheme(text,p,true); }
            }
            let start = p;
            var col = 0;
            var break_at = start;
            var break_width = 0;
            var space = false;
            while p < end {
                let next = hx::next_grapheme(text,p,true);
                let w = hx::unicode_span_width(text,p,next);
                let is_space = breakable(text, p);
                if is_space && !space { break_at = p; break_width = col; }
                if col + w > width {
                    if break_at > start && (max_wrap < 0 || col-break_width <= max_wrap) {
                        p = break_at; col = break_width;
                    }
                    else if p == start { p = next; }
                    break;
                }
                col += w;
                p = next;
                space = is_space;
            }
            var stop = p;
            if p == end && space {
                stop = break_at;
                col = break_width;
            }
            if stop > start || start == end {
                rows.push(TextLine { start: start, end: stop, width: col });
                widest = max(widest, col);
                if rows.len == max_rows { return widest; }
            }
            if p == end { break; }
            trim_next = true;
            while p < end && breakable(text, p) { p = hx::next_grapheme(text,p,true); }
            if p == end { break; }
        }
        if p == text.len { break; }
        p = hx::next_grapheme(text,p,true);
        trim_next = trim_leading;
    }
    widest
}
