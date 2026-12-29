// Scrolling and selection state from helix-tui/src/widgets/list.rs.
namespace tui;
import std;
import tui.buffer;

fn list_bounds(f: Frame&, a: Rect, total: i64, selected: i64, pages: bool) -> i64 {
    let current = clamp(selected, 0, max(0,total - 1));
    let offset = if pages { current - current % max(1,a.height) }
        else { clamp(current + 1 - a.height, 0, max(0,total - a.height)) };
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

fn scrollbar(f: Frame&, a: Rect, total: i64, offset: i64, base: Style) {
    if total <= a.height || a.height == 0 || a.width == 0 { return; }
    let thumb = min(a.height, (a.height * a.height + total - 1) / total);
    let at = (a.height - thumb) * offset / max(1, total - a.height);
    let color = get_style(f.theme, "ui.menu.scroll");
    for i in a.height {
        let fg = if i >= at && i < at + thumb { color.fg } else { color.bg };
        put(f,right(a) - 1,a.y + i,"▐",1,patch(base,Style { fg: fg, .. }));
    }
}
