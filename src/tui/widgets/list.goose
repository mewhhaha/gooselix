// Scrolling and selection state from helix-tui/src/widgets/list.rs.
namespace tui;
import std;
import tui.buffer;

fn menu_offset(scroll: i64, current: i64, height: i64) -> i64 {
    clamp(scroll, max(0, current+1-max(1, height)), current)
}

fn list_bounds(f: Frame&, a: Rect, total: i64, selected: i64, pages: bool) -> i64 {
    let current = clamp(selected, 0, max(0, total - 1));
    // Pickers move by pages. Menus retain their current top row until
    // the selection would leave the visible window in either direction.
    var offset = current - current % max(1, a.height);
    if !pages {
        offset = menu_offset(f.menu_scroll, current, a.height);
        f.menu_scroll = offset;
        f.menu_visible = true;
    }
    f.list_area = a;
    f.list_offset = offset;
    f.list_count = total;
    offset
}

fn item_at(f: const Frame&, x: i64, y: i64) -> i64 {
    if !inside(f.list_area, x, y) { return -1; }
    let index = f.list_offset + y - f.list_area.y;
    if index < f.list_count { index } else { -1 }
}

fn scrollbar(f: Frame&, a: Rect, total: i64, offset: i64, base: Style,
             left: bool = false, on_border: bool = false) {
    if total <= a.height || a.height == 0 || a.width == 0 { return; }
    let thumb = min(a.height, (a.height * a.height + total - 1) / total);
    let at = (a.height - thumb) * offset / max(1, total - a.height);
    let color = get_style(f.theme, "ui.menu.scroll");
    for i in a.height {
        let selected = i >= at && i < at + thumb;
        if !selected && left { continue; }
        let fg = if selected { color.fg } else { color.bg };
        let x = if on_border { right(a) } else { right(a)-1 };
        // The menu paints its selection through the right-hand padding.
        // The half block only replaces that cell's symbol and foreground.
        var cell = patch(base, cell_at(f, x, a.y+i).style);
        cell.fg = if fg == INHERIT { RESET } else { fg };
        put(f, x, a.y + i, if left { "▌" } else { "▐" }, 1, cell);
    }
}
