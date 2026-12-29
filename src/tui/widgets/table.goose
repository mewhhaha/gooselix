// Port of helix-tui/src/widgets/table.rs. Rows support tab-separated cells;
// column measurement is restricted to the visible set for large file lists.
namespace tui;
import std;
import core.chars;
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
             query: const u8[:]) {
    var col = 0;
    var p = 0;
    var q = 0;
    var x = a.x;
    var start = x;
    let matched = patch(patch(style,get_style(f.theme,"special")),Style { add: BOLD, .. });
    while p < item.len && x < right(a) {
        if item[p] == '\t' {
            start += widths[col] + 1;
            x = start;
            col += 1;
            p += 1;
            continue;
        }
        let end = hx::next_grapheme(item,p);
        let width = hx::grapheme_width(item,p,x - start,4);
        if x + width > right(a) { break; }
        while q < query.len && query[q] == ' ' { q += 1; }
        var emphasis = false;
        if q < query.len {
            if item[p] < 128 && query[q] < 128 {
                emphasis = item[p] == query[q] || (ascii::is_alpha(item[p]) && (item[p] | 32) == (query[q] | 32));
            } else { emphasis = hx::char_at(item,p) == hx::char_at(query,q); }
            if emphasis { q = hx::next_grapheme(query,q); }
        }
        put(f,x,a.y,item[p..end],width,if emphasis { matched } else { style });
        x += width;
        p = end;
    }
}

fn table(f: Frame&, a: Rect, items: const u8[:], rows: const TextLine[:],
         selected: i64, query: const u8[:], picker: bool) {
    if area(a) == 0 { return; }
    let offset = list_bounds(f,a,rows.len,selected,picker);
    let visible = rows[offset..min(offset + a.height,rows.len)];
    var widths: i64[>..] = [];
    table_columns(items,visible,widths);
    let base = if picker { f.base } else { themed(f,"ui.menu") };
    let focus = patch(base,get_style(f.theme,if picker { "ui.text.focus" } else { "ui.menu.selected" }));
    let reserve = if !picker && rows.len > a.height { 1 } else { 0 };
    for row, i in visible {
        let current = i + offset == selected;
        let style = if current { focus } else { base };
        let line = rect(a.x,a.y + i,a.width - reserve,1);
        fill(f,line,style);
        if picker && current { let _ = set_string(f,line.x,line.y," > ",line.width,focus); }
        table_row(f,clip_left(line,if picker { 3 } else { 1 }),items[row.start..row.end],widths,style,query);
    }
    if reserve > 0 { scrollbar(f,a,rows.len,offset,base); }
}
