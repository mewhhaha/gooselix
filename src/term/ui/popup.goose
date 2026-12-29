// Port of helix-term/src/ui/popup.rs. Reserve the cursor row, choose an
// above/below placement and scroll overflowing documentation in half-pages.
namespace tui;
import std;
import tui.widgets.borders;
import tui.widgets.list;
import term.ui.markdown;

fn popup_area(f: const Frame&, width: i64, height: i64, prefer_above: bool) -> Rect {
    let a = clip_bottom(f.bounds,1);
    let rel_x = max(0,f.cursor.x);
    let rel_y = clamp(f.cursor.y,0,a.height);
    let above = rel_y;
    let below = max(0,a.height - rel_y - 1);
    var up = if prefer_above { above >= 6 } else { below < 6 };
    if max(above,below) < 6 { up = above > below; }
    let w = min(clamp(width,0,120),max(0,a.width - 2));
    let h = min(clamp(height,0,26),if up { above } else { below });
    rect(min(rel_x,max(0,a.width - w - 2)),if up { rel_y - h } else { rel_y + 1 },w,h)
}

fn markdown_box(f: Frame&, a: Rect, title: const u8[:], doc: const Markdown&, half_pages: i64) {
    if area(a) == 0 { return; }
    let style = themed(f,"ui.popup");
    var content = a;
    if title.len != 0 && a.height >= 4 && a.width >= 5 {
        content = bordered(f,a,title,style,patch(style,get_style(f.theme,"ui.text.focus")));
    } else { fill(f,a,style); }
    let inner = clip_right(clip_left(content,1),1);
    var rows: TextLine[>..] = [];
    let _ = wrap_text(doc.text,inner.width,false,rows);
    let page = max(1,inner.height / 2);
    let offset = min(max(0,rows.len - inner.height),clamp(half_pages,0,rows.len) * page);
    paragraph(f,inner,doc.text,rows,offset,style,doc.spans);
    scrollbar(f,content,rows.len,offset,style);
}

fn popup(f: Frame&, title: const u8[:], body: const u8[:], half_pages: i64 = 0) {
    var doc = Markdown {};
    parse_markdown(doc,f.theme,body,f.color_swatches,f.color_values);
    var rows: TextLine[>..] = [];
    let margin = if title.len == 0 { 2 } else { 4 };
    let max_width = min(f.bounds.width - 2,120) - margin;
    let width = wrap_text(doc.text,max_width,false,rows);
    let a = popup_area(f,max(width,text_width(title)) + margin,rows.len + margin - 2,false);
    markdown_box(f,a,title,doc,half_pages);
}
