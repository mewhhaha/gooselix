// Port of helix-tui/src/widgets/table.rs. Rows support tab-separated cells;
// column measurement is restricted to the visible set for large file lists.
namespace tui;
import std;
import core.chars;
import core.fuzzy;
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
                widths[col] = max(widths[col], text_width(items[start..i]));
                start = i + 1;
                col += 1;
            }
        }
    }
}

fn table_width(widths: const i64[:]) -> i64 {
    var width = max(0,widths.len - 1);
    for w in widths { width += w; }
    width
}

fn table_row(f: Frame&, a: Rect, item: const u8[:], widths: const i64[:], style: Style,
             positions: const i64[:], truncate_start: bool, path: bool = false,
             location: bool = false, focus_style: Style = Style {}) {
    var col = 0;
    var p = 0;
    var q = 0;
    var x = a.x;
    var start = x;
    let matched = patch(patch(style,get_style(f.theme,"special")),Style { add: BOLD, .. });
    // PathStyleConfig from helix-term/src/commands.rs. Keep the final
    // filename as plain text, even when the row is clipped on the left.
    var directory_end = 0;
    var colon = item.len;
    if path {
        for c,i in item { if c == '/' { directory_end = i+1; } }
        if location {
            var j = item.len;
            while j > directory_end && ascii::is_digit(item[j-1]) { j -= 1; }
            if j < item.len && j > directory_end && item[j-1] == ':' { colon = j-1; }
        }
    }
    let directory = patch(style,get_style(f.theme,"ui.text.directory"));
    let number = patch(style,get_style(f.theme,"constant.numeric.integer"));
    let punctuation = patch(style,get_style(f.theme,"punctuation"));
    if truncate_start && widths.len == 1 && a.width > 1 {
        var width = text_width(item);
        if width > a.width {
            while p < item.len && width > a.width-1 {
                let after = hx::next_grapheme(item,p,true);
                width -= hx::grapheme_width(item,p,0,4,after);
                p = after;
            }
            put(f,x,a.y,"…",1,style);
            x += 1;
        }
    }
    while p < item.len && x < right(a) {
        if item[p] == '\t' {
            if col+1 >= widths.len {
                x += hx::tab_width_at(x-start,4);
                p += 1;
                continue;
            }
            start += widths[col] + 1;
            x = start;
            col += 1;
            p += 1;
            continue;
        }
        let end = hx::next_grapheme(item,p,true);
        let width = hx::grapheme_width(item,p,x-start,4,end);
        if x + width > right(a) { break; }
        while q < positions.len && positions[q] < p { q += 1; }
        let emphasis = q < positions.len && positions[q] == p;
        let paint = if emphasis { matched } else if p < directory_end { directory }
                    else if p > colon { number } else if p == colon { punctuation } else { style };
        put(f,x,a.y,item[p..end],width,patch(paint,focus_style));
        x += width;
        p = end;
    }
}

fn table_page(f: Frame&, a: Rect, items: const u8[:], visible: const TextLine[:],
              selected: i64, query: const u8[:], picker: bool, paths: bool,
              location: bool = false) {
    var widths: i64[>..] = [];
    table_columns(items,visible,widths);
    let base = if picker { f.base } else { themed(f,"ui.menu") };
    let focus = patch(base,get_style(f.theme,if picker { "ui.text.focus" } else { "ui.menu.selected" }));
    let reserve = if !picker && f.list_count > a.height { 1 } else { 0 };
    var matcher = fuzzy::Matcher {};
    fuzzy::parse(matcher,query,paths);
    var positions: i64[>..] = [];
    for row,i in visible {
        let current = i + f.list_offset == selected;
        let item = items[row.start..row.end];
        let normal = if picker && ends_with(item,"/") { themed(f,"ui.text.directory") } else { base };
        let style = if current { focus } else { normal };
        let line = rect(a.x,a.y+i,a.width-reserve,1);
        fill(f,line,style);
        if picker && current { let _ = set_string(f,line.x,line.y," > ",line.width,focus); }
        positions.clear();
        if query.len > 0 { let _ = fuzzy::indices(matcher,item,positions); }
        let overlay = if current && picker { get_style(f.theme,"ui.text.focus") } else { Style {} };
        table_row(f,clip_left(line,if picker { 3 } else { 1 }),item,widths,style,positions,
                  paths,paths,location,overlay);
    }
    if reserve > 0 { scrollbar(f,a,f.list_count,f.list_offset,base); }
}

fn table(f: Frame&, a: Rect, items: const u8[:], rows: const TextLine[:],
         selected: i64, query: const u8[:], picker: bool) {
    if area(a) == 0 { return; }
    let offset = list_bounds(f,a,rows.len,selected,picker);
    let visible = rows[offset..min(offset+a.height,rows.len)];
    table_page(f,a,items,visible,selected,query,picker,false);
}
