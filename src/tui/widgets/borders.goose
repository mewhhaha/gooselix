// Port of helix-tui/src/widgets/block.rs.
namespace tui;
import tui.text;
import tui.symbols;

fn horizontal_rule(f: Frame&, x: i64, y: i64, width: i64, style: Style) {
    for i in width { put(f, x + i, y, PLAIN.horizontal, 1, style); }
}

fn bordered(f: Frame&, area: Rect, title: const u8[:], style: Style, border: Style, lines: Lines = PLAIN) -> Rect {
    let a = intersection(area, f.bounds);
    fill(f, a, style);
    if a.width < 2 || a.height < 2 { return a; }
    let right_x = right(a) - 1;
    let last_y = bottom(a) - 1;
    for x in a.x + 1..right_x {
        put(f, x, a.y, lines.horizontal, 1, border);
        put(f, x, last_y, lines.horizontal, 1, border);
    }
    for y in a.y + 1..last_y {
        put(f, a.x, y, lines.vertical, 1, border);
        put(f, right_x, y, lines.vertical, 1, border);
    }
    put(f, a.x, a.y, lines.top_left, 1, border);
    put(f, right_x, a.y, lines.top_right, 1, border);
    put(f, a.x, last_y, lines.bottom_left, 1, border);
    put(f, right_x, last_y, lines.bottom_right, 1, border);
    if title.len != 0 && a.width >= 5 {
        var label: u8[>..] = [];
        format(label, " ", title, " ");
        let _ = set_string(f, a.x + 1, a.y, label, a.width - 2, border);
    }
    inner(a, Margin { horizontal: 1, vertical: 1 })
}
