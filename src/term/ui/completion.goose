// Port of helix-term/src/ui/completion.rs. Prefer documentation to the
// right of the menu. Fallback to the larger free vertical area.
namespace tui;
import std;
import term.ui.menu;

fn completion(f: Frame&, items: const u8[:], selected: i64, documentation: const u8[:] = "",
              styles: const i64[:] = [], columns: i64[2] = [0;2], revision: i64 = -1,
              first: i64 = 0, total: i64 = -1, documented: bool = false) {
    if items.len == 0 { return; }
    // The trigger column survives provisional insertion on this row.
    // Moving to a different visual line reanchors the popup.
    let actual = f.cursor;
    if f.completion_anchor.y != actual.y || f.completion_anchor.x < 0 {
        f.completion_anchor = actual;
    }
    f.completion_visible = true;
    f.completion_index = selected;
    f.cursor = f.completion_anchor;
    let a = menu(f, items, selected, true, styles, columns, revision, first, total);
    f.completion_area = a;
    f.cursor = actual;
    // On a very short terminal the menu can have zero rows while
    // documentation still fits below the cursor.
    if (documentation.len == 0 && !documented) || f.bounds.width <= 2 { return; }
    // Documentation may cover the command line, as in Helix.
    let available = f.bounds;
    let right_space = right(available) - right(a);
    var doc = Markdown {};
    var rows: TextLine[>..] = [];
    var box = Rect {};
    if right_space > 30 {
        let width = layout_markdown(f, doc, documentation, min(120, right_space-2), rows);
        box = rect(right(a), a.y, width+2, min(doc.measured_rows+2, bottom(available)-a.y));
    } else {
        let above = max(0, min(f.cursor.y, a.y) - 1);
        let below = max(0, bottom(available) - max(f.cursor.y, bottom(a)) - 1);
        if max(above, below) < 2 { return; }
        let h = min(15, max(above, below));
        box = rect(0, if above > below { 0 } else { bottom(available)-below }, available.width, h);
        let _ = layout_markdown(f, doc, documentation, box.width-2, rows);
    }
    let style = popup_style(f);
    if popup_border() {
        let _ = bordered(f, box, "", style, style);
    }
    else { fill(f, box, style); }
    paragraph(f, inner(box, Margin { horizontal: 1, vertical: 1 }), doc.text, rows, 0, style, doc.spans);
}
