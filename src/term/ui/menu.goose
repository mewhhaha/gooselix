// Port of helix-term/src/ui/menu.rs. A menu is anchored to the active
// cursor and is capped at ten visible items. The model owns selection.
namespace tui;
import std;
import tui.widgets.table;
import term.ui.popup;

fn menu_style(f: const Frame&) -> Style {
    if scope_index(f.theme, "ui.menu") >= 0 { return cleared(f, "ui.menu"); }
    cleared(f, "ui.text")
}

let MENU_ROWS = 10;

// A shorter popup fits entirely inside this page. Its first row can
// move down to keep the selection visible, never above the page start.
fn menu_page(f: const Frame&, count: i64, selected: i64) -> i64, i64 {
    let scroll = if count == f.menu_total { f.menu_scroll } else { 0 };
    let current = clamp(selected, 0, max(0, count-1));
    let first = menu_offset(scroll, current, MENU_ROWS);
    return first, min(first + MENU_ROWS, count);
}

// All rows contribute to column widths, even outside the viewport.
// Reuse that measurement while moving through an unchanged candidate set.
fn menu_metrics(f: Frame&, items: const u8[:], revision: i64 = -1, measured: bool = false,
                first: i64 = 0, total: i64 = -1) {
    if first == f.menu_first && (total < 0 || total == f.menu_total) {
        if revision >= 0 && revision == f.menu_revision { return; }
        if revision < 0 && items.len > 0 && f.menu_source == items { return; }
    }
    let previous = f.menu_total;
    f.menu_revision = revision;
    item_lines(items, f.menu_items);
    f.menu_first = first;
    f.menu_total = if total < 0 { f.menu_items.len } else { total };
    if previous != f.menu_total { f.menu_scroll = 0; }
    // Completion columns already account for hidden provider options
    // and all current local matches. Keep the revision's row offsets
    // independently, since resolving a swatch can change just the width.
    if measured { f.menu_columns.clear(); f.menu_columns.resize(2, 0); }
    else { table_columns(items, f.menu_items, f.menu_columns); }
    f.menu_source.clear();
    if revision < 0 && items.len <= 524288 && f.menu_items.len <= 16384 && f.menu_columns.len <= 256 {
        f.menu_source.append(items);
    }
}

fn menu(f: Frame&, items: const u8[:], selected: i64, completion_items: bool = false,
        styles: const i64[:] = [], columns: i64[2] = [0;2], revision: i64 = -1,
        first: i64 = 0, total: i64 = -1) -> Rect {
    menu_metrics(f, items, revision, completion_items && revision >= 0 && columns[0] > 0, first, total);
    if f.menu_items.len == 0 { return Rect {}; }
    var widths: i64[>..] = [];
    widths.append(f.menu_columns);
    if completion_items {
        // Even a server that omits the kind supplies two logical cells.
        if widths.len == 1 { widths.push(0); }
        widths[0] = max(widths[0], columns[0]);
        widths[1] = max(widths[1], columns[1]);
    }
    if completion_items && revision < 0 && widths.len >= 2 && widths[1] < 7 {
        // The extra space and swatch count toward the shared kind column,
        // even if the corresponding color is currently off-screen.
        for value in styles { if value >= 0 { widths[1] = 7; break; } }
    }
    let limit, draw = popup_limits(f, false, menu_border());
    let height = min(min(MENU_ROWS, f.menu_total), limit.height);
    let overflow = f.menu_total > height;
    let width = min(limit.width, table_width(widths)+2+(if overflow { 1 } else { 0 }));
    let border = if draw { 2 } else { 0 };
    let a = popup_area(f, width+border, height+border, false);
    let base = menu_style(f);
    erase_edges(f, a);
    let contents = if draw { bordered(f, a, "", base, base) } else { a };
    if area(contents) == 0 { return a; }
    menu_rows(f, contents, items, widths, selected, completion_items, styles);
    a
}

fn menu_rows(f: Frame&, contents: Rect, items: const u8[:], widths: const i64[:],
             selected: i64, completion_items: bool = false, styles: const i64[:] = []) {
    // The rows follow the setting, even in a popup too low for its border.
    let draw = menu_border();
    let base = menu_style(f);
    fill(f, contents, base);
    let focus = patch(base, get_style(f.theme, "ui.menu.selected"));
    let first = list_bounds(f, contents, f.menu_total, selected, false);
    for i in first..min(first+contents.height, f.menu_total) {
        let index = i - f.menu_first;
        let row = f.menu_items[index];
        let value = items[row.start..row.end];
        let y = contents.y+i-first;
        let line = rect(contents.x, y, contents.width, 1);
        let text = clip_right(clip_left(line, 1), 1);
        let style = if i == selected { focus } else { base };
        if i == selected { fill(f, if draw { text } else { line }, style); }
        table_row(f, text, value, widths, style, [], false, false);
        if completion_items {
            let metadata = if index < styles.len { styles[index] } else { -1 };
            let focus_style = if i == selected { get_style(f.theme, "ui.menu.selected") } else { Style {} };
            completion_row(f, text, value, widths, base, focus_style, metadata);
        }
    }
    if f.menu_total > contents.height { scrollbar(f, contents, f.menu_total, first, base, draw); }
}

// CompletionItem::format in helix-term/src/ui/completion.rs. Plain and
// deprecated labels have metadata -1 and -2. Color items store RGB in
// the low 24 bits with an optional deprecated flag immediately above.
fn completion_row(f: Frame&, area: Rect, value: const u8[:], widths: const i64[:],
                  base: Style, focus: Style, metadata: i64) {
    let label, kind, _ = split_once(value, '\t');
    let deprecated = metadata == -2 || (metadata >= 0 && (metadata & 0x1000000) != 0);
    if deprecated || kind == "folder" {
        let overlay = if deprecated { Style { add: CROSSED_OUT, .. } }
                      else { get_style(f.theme, "ui.text.directory") };
        // The label ends before a wide grapheme that does not fit.
        var width = 0;
        var p = 0;
        while p < label.len {
            let next = hx::next_grapheme(label, p, true);
            let cells = text_width(label[p..next]);
            if width+cells > area.width { break; }
            width += cells;
            p = next;
        }
        set_style(f, rect(area.x, area.y, width, 1), patch(overlay, focus));
    }
    if metadata >= 0 && kind == "color" && widths.len > 1 {
        let x = area.x+widths[0]+7;
        if x < right(area) {
            let swatch = patch(base, Style { fg: (metadata & 0xffffff) as i32, .. });
            put(f, x, area.y, "■", 1, patch(swatch, focus));
        }
    }
}
