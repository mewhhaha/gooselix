// Port of helix-term/src/ui/completion.rs. Prefer documentation to the
// right of the menu. Fallback to the larger free vertical area.
namespace tui;
import std;
import term.ui.menu;

fn completion(f: Frame&, items: const u8[:], selected: i64, documentation: const u8[:] = "") {
    if items.len == 0 { return; }
    let a = menu(f,items,selected);
    if documentation.len == 0 || area(a) == 0 { return; }
    let available = clip_bottom(f.bounds,1);
    let right_space = right(available) - right(a);
    var box = Rect {};
    if right_space > 30 {
        box = rect(right(a),a.y,right_space,bottom(available) - a.y);
    } else {
        let above = max(0,min(f.cursor.y,a.y) - 1);
        let below = max(0,bottom(available) - max(f.cursor.y + 1,bottom(a)));
        if max(above,below) < 2 { return; }
        let h = min(15,max(above,below));
        box = rect(0,if above > below { 0 } else { available.height - h },available.width,h);
    }
    var doc = Markdown {};
    parse_markdown(doc,f.theme,documentation);
    var rows: TextLine[>..] = [];
    let width = wrap_text(doc.text,box.width - 2,false,rows);
    box.width = min(box.width,width + 2);
    box.height = min(box.height,rows.len);
    markdown_box(f,box,"",doc,0);
}
