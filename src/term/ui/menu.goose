// Port of helix-term/src/ui/menu.rs. A menu is anchored to the active
// cursor and is capped at ten visible items. The model owns selection.
namespace tui;
import std;
import tui.widgets.table;
import term.ui.popup;

// All rows contribute to column widths, even outside the viewport.
// Reuse that measurement while moving through an unchanged candidate set.
fn menu_metrics(f: Frame&, items: const u8[:], rows: TextLine[>..]&, widths: i64[>..]&) {
    if items.len > 0 && f.menu_source == items {
        rows.append(f.menu_items);
        widths.append(f.menu_columns);
        return;
    }
    item_lines(items,rows);
    table_columns(items,rows,widths);
    f.menu_source.clear();
    if items.len <= 524288 && rows.len <= 16384 && widths.len <= 256 {
        f.menu_source.append(items);
        f.menu_items.clear();
        f.menu_items.append(rows);
        f.menu_columns.clear();
        f.menu_columns.append(widths);
    }
}

fn menu(f: Frame&, items: const u8[:], selected: i64) -> Rect {
    var rows: TextLine[>..] = [];
    var widths: i64[>..] = [];
    menu_metrics(f,items,rows,widths);
    if rows.len == 0 { return Rect {}; }
    let limit,draw = popup_limits(f,false,menu_border());
    let height = min(min(10,rows.len),limit.height);
    let overflow = rows.len > height;
    let width = min(limit.width,table_width(widths)+2+(if overflow { 1 } else { 0 }));
    let border = if draw { 2 } else { 0 };
    let a = popup_area(f,width+border,height+border,false);
    let base = themed(f,"ui.menu");
    let contents = if draw { bordered(f,a,"",base,base) } else { a };
    if area(contents) == 0 { return a; }
    menu_rows(f,contents,items,rows,widths,selected,draw);
    a
}

fn menu_rows(f: Frame&, contents: Rect, items: const u8[:], rows: const TextLine[:],
             widths: const i64[:], selected: i64, draw: bool) {
    let base = themed(f,"ui.menu");
    fill(f,contents,base);
    let focus = patch(base,get_style(f.theme,"ui.menu.selected"));
    let first = list_bounds(f,contents,rows.len,selected,false);
    for i in first..min(first+contents.height,rows.len) {
        let row = rows[i];
        let value = items[row.start..row.end];
        let y = contents.y+i-first;
        let line = rect(contents.x,y,contents.width,1);
        let text = clip_right(clip_left(line,1),1);
        let style = if i == selected { focus } else { base };
        if i == selected { fill(f,if draw { text } else { line },style); }
        table_row(f,text,value,widths,style,[],false,false);
    }
    if rows.len > contents.height { scrollbar(f,contents,rows.len,first,base,draw); }
}
