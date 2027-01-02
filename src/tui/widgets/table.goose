// Port of helix-tui/src/widgets/table.rs. Rows support tab-separated cells;
// column measurement is restricted to the visible set for large file lists.
namespace tui;
import std;
import core.chars;
import core.fuzzy;
import term.ui.picker.row_cache;
import core.graphemes;
import tui.widgets.list;
import tui.widgets.reflow;

fn table_columns(items: const u8[:], rows: const TextLine[:], widths: i64[>..]&) {
    widths.clear();
    for row in rows {
        var start = row.start;
        var col = 0;
        for i in row.start..row.end + 1 {
            if i == row.end || items[i] == '\t' {
                if widths.len == col { widths.push(0); }
                // Cells contain no tabs. Their UTF-8 byte length bounds
                // their display width, even for wide graphemes.
                if i-start > widths[col] {
                    widths[col] = max(widths[col], span_width(items[start..i]));
                }
                start = i + 1;
                col += 1;
            }
        }
    }
}

fn table_width(widths: const i64[:]) -> i64 {
    var width = max(0, widths.len - 1);
    for w in widths { width += w; }
    width
}

// PathStyleConfig from helix-term/src/commands.rs. A location is a path
// with a line number.
enum PathStyle { Plain, Path, Location }

struct RowLook {
    matches: const i64[:] = [], // the characters that the query found
    truncate_start: bool = false,
    path: PathStyle = PathStyle.Plain,
    focus: Style = Style {},
    width: i64 = -1, // if it has been measured
}

// The ends of the directory and of the name before the line number.
fn path_parts(item: const u8[:], path: PathStyle) -> i64, i64 {
    if path == PathStyle.Plain { return 0, item.len; }
    var directory_end = 0;
    for c, i in item { if c == '/' { directory_end = i+1; } }
    if path == PathStyle.Path { return directory_end, item.len; }
    var j = item.len;
    while j > directory_end && ascii::is_digit(item[j-1]) { j -= 1; }
    let numbered = j < item.len && j > directory_end && item[j-1] == ':';
    return directory_end, if numbered { j-1 } else { item.len };
}

// Print cells up to the first carriage return, which separates the visible
// line from the text that is only searched.
fn table_row(f: Frame&, a: Rect, item: const u8[:], widths: const i64[:], style: Style, look: RowLook = RowLook {}) {
    var col = 0;
    var p = 0;
    var q = 0;
    var x = a.x;
    var start = x;
    let base = patch(style, look.focus);
    let special = patch(get_style(f.theme, "special"), Style { add: BOLD, .. });
    // Keep the final filename as plain text, even when the row is clipped
    // on the left.
    let directory_end, colon = path_parts(item, look.path);
    let directory = if directory_end > 0 { patch(style, get_style(f.theme, "ui.text.directory")) } else { style };
    let number = if colon < item.len { patch(style, get_style(f.theme, "constant.numeric.integer")) } else { style };
    let punctuation = if colon < item.len { patch(style, get_style(f.theme, "punctuation")) } else { style };
    if look.truncate_start && widths.len == 1 && a.width > 0 {
        var width = if look.width >= 0 { look.width } else { span_width(item) };
        if width > a.width {
            while p < item.len && width > a.width-1 {
                let after = hx::next_grapheme(item, p, true);
                width -= hx::unicode_span_width(item, p, after);
                p = after;
            }
            // Only the spans carry their own style.
            put(f, x, a.y, "…", 1, cell_at(f, x, a.y).style);
            // The suffix is right-aligned, even if a wide cluster
            // could not fit next to the leading ellipsis.
            x = max(x+1, right(a)-width);
        }
    }
    while p < item.len && x < right(a) && item[p] != '\r' {
        if item[p] == '\t' {
            if col+1 >= widths.len {
                x += hx::tab_width_at(x-start, 4);
                p += 1;
                continue;
            }
            start += widths[col] + 1;
            x = start;
            col += 1;
            p += 1;
            continue;
        }
        while q < look.matches.len && look.matches[q] < p { q += 1; }
        let emphasis = q < look.matches.len && look.matches[q] == p;
        let span = if p < directory_end { directory } else if p > colon { number }
                   else if p == colon { punctuation } else { style };
        let paint = if emphasis { patch(patch(span, special), look.focus) }
                    else if p < directory_end || p >= colon { patch(span, look.focus) } else { base };
        // Most labels contain long printable ASCII runs. A following
        // UTF-8 byte could start a combining sequence, so use the full
        // grapheme path for the last character before non-ASCII text.
        if item[p] >= 32 && item[p] < 127 && (p+1 == item.len || item[p+1] < 128) {
            put(f, x, a.y, item[p..p+1], 1, paint);
            p += 1;
            x += 1;
            continue;
        }
        let end = hx::next_grapheme(item, p, true);
        let width = hx::unicode_span_width(item, p, end);
        if width == 0 { p = end; continue; }
        if x + width > right(a) { break; }
        put(f, x, a.y, item[p..end], width, paint);
        x += width;
        p = end;
    }
}

fn table_page(f: Frame&, a: Rect, items: const u8[:], visible: const TextLine[:],
              selected: i64, query: const u8[:], picker: bool, paths: PathStyle = PathStyle.Plain,
              cached: bool = false) {
    let any_path = paths != PathStyle.Plain;
    var widths: i64[>..] = [];
    // Only multi-column rows share a width. Ordinary file names can use
    // the measured width stored beside their matched grapheme offsets.
    if visible.len > 0 && find(items[visible[0].start..visible[visible.len-1].end], "\t") >= 0 {
        table_columns(items, visible, widths);
    } else { widths.push(0); }
    let base = if picker { f.base } else { themed(f, "ui.menu") };
    let focus = patch(base, get_style(f.theme, if picker { "ui.text.focus" } else { "ui.menu.selected" }));
    let reserve = if !picker && f.list_count > a.height { 1 } else { 0 };
    var matcher = fuzzy::Matcher {};
    fuzzy::parse(matcher, query, any_path);
    var positions: i64[>..] = [];
    for row, i in visible {
        let current = i + f.list_offset == selected;
        let item = items[row.start..row.end];
        let style = if current { focus } else { base };
        let line = rect(a.x, a.y+i, a.width-reserve, 1);
        fill(f, line, style);
        if picker && current { let _ = set_string(f, line.x, line.y, " > ", line.width, focus); }
        var slot = -1;
        var width = -1;
        if cached && (any_path || query.len > 0) {
            slot, width = measure_item(f.picker_rows, f.list_offset+i, 0, item);
        }
        row_matches(f.picker_rows, slot, matcher, item, positions);
        let overlay = if current && picker { get_style(f.theme, "ui.text.focus") } else { Style {} };
        table_row(f, clip_left(line, if picker { 3 } else { 1 }), item, widths, style,
                  RowLook { positions, any_path, paths, overlay, width });
    }
    if reserve > 0 { scrollbar(f, a, f.list_count, f.list_offset, base); }
}

fn table(f: Frame&, a: Rect, items: const u8[:], rows: const TextLine[:],
         selected: i64, query: const u8[:], picker: bool) {
    if area(a) == 0 { return; }
    let offset = list_bounds(f, a, rows.len, selected, picker);
    let visible = rows[offset..min(offset+a.height, rows.len)];
    table_page(f, a, items, visible, selected, query, picker);
}
