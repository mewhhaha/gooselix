// Port of helix-term/src/ui/editor.rs::render_bufferline.
namespace tui;
import stdx.path;
import core.history;
import view.document;
import tui.buffer;
import tui.text;

fn bufferline_style(f: const Frame&, scope: const u8[:], fallback: const u8[:]) -> Style {
    if scope_index(f.theme, scope) >= 0 { return get_style(f.theme, scope); }
    get_style(f.theme, fallback)
}

// Return the area left for the view tree. Filter closed document slots
// before deciding whether the "multiple" mode should reserve a row.
fn bufferline(f: Frame&, docs: const editor::Document[:], current: i64, mode: Bufferline, previewing: bool = false) -> Rect {
    let a = screen(f.bounds.width, f.bounds.height);
    if mode == Bufferline.Never || area(a) == 0 { return a; }
    if mode == Bufferline.Multiple {
        var count = 0;
        for &doc in docs {
            if doc.active { count += 1; }
            if count > 1 { break; }
        }
        if count <= 1 { return a; }
    }
    let bg = patch(base_style(), bufferline_style(f, "ui.bufferline.background", "ui.statusline"));
    let active = patch(bg, bufferline_style(f, "ui.bufferline.active", "ui.statusline.active"));
    let inactive = patch(bg, bufferline_style(f, "ui.bufferline", "ui.statusline.inactive"));
    fill(f, rect(a.x, a.y, a.width, 1), bg);
    var x = a.x;
    var name: u8[..4112] = "";
    for &doc, i in docs {
        if !doc.active { continue; }
        name.clear();
        name.push(' ');
        if doc.path.len == 0 { name.append("[scratch]"); }
        else {
            // As in Path::to_str, an undecodable name leaves its tab blank.
            let base = path::basename(doc.path);
            if hx::valid_utf8(base) { name.append(base); }
        }
        // Helix previews a completion in the document itself.
        if hx::modified(doc.branch) || (previewing && current == i) { name.append("[+]"); }
        name.push(' ');
        let style = if current == i { active } else { inactive };
        x += set_string(f, x, a.y, name, right(a)-x, style, false, true);
        if x >= right(a) { break; }
    }
    clip_top(a, 1)
}
