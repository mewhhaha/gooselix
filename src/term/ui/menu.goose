// Port of helix-term/src/ui/menu.rs. A menu is anchored to the active
// cursor and is capped at ten visible items. The model owns selection.
namespace tui;
import std;
import tui.widgets.table;
import term.ui.popup;

fn menu(f: Frame&, items: const u8[:], selected: i64) -> Rect {
    var rows: TextLine[>..] = [];
    item_lines(items,rows);
    var widths: i64[>..] = [];
    table_columns(items,rows,widths);
    let width = table_width(widths) + 2;
    let height = min(10,rows.len);
    var a = popup_area(f,width,height,false);
    if rows.len > a.height { a = popup_area(f,width + 1,height,false); }
    fill(f,a,themed(f,"ui.menu"));
    table(f,a,items,rows,selected,"",false);
    a
}
