// Port of helix-term/src/ui/popup.rs. Reserve the cursor row, choose an
// above/below placement and scroll overflowing documentation in half-pages.
namespace tui;
import std;
import tui.backend.protocol;
import tui.widgets.borders;
import tui.widgets.list;
import term.ui.markdown;

fn popup_area(f: const Frame&, width: i64, height: i64, prefer_above: bool) -> Rect {
    // Popups occupy a compositor layer above both the status and
    // message rows. The last terminal row is available for content.
    let a = f.bounds;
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
    f.popup_area = a;
    if area(a) == 0 { return; }
    let style = themed(f,"ui.popup");
    var content = a;
    if title.len != 0 && a.height >= 4 && a.width >= 5 {
        content = bordered(f,a,title,style,patch(style,get_style(f.theme,"ui.text.focus")));
    } else { fill(f,a,style); }
    let inner = clip_right(clip_left(content,1),1);
    var rows: TextLine[>..] = [];
    let _ = wrap_text(doc.text,inner.width,false,rows);
    let offset = popup_scroll(f,rows.len,inner.height,half_pages);
    paragraph(f,inner,doc.text,rows,offset,style,doc.spans);
    scrollbar(f,content,rows.len,offset,style);
}

fn popup(f: Frame&, title: const u8[:], body: const u8[:], half_pages: i64 = 0) {
    var doc = Markdown {};
    var rows: TextLine[>..] = [];
    let margin = if title.len == 0 { 2 } else { 4 };
    let max_width = min(f.bounds.width - 2,120) - margin;
    let width = layout_markdown(f,doc,body,max_width,rows);
    let a = popup_area(f,max(width,text_width(title)) + margin,rows.len + margin - 2,false);
    markdown_box(f,a,title,doc,half_pages);
}

// Popup borders are additional to the child's own padding. Suppress
// them on a narrow terminal to keep at least two rows for the content.
fn popup_limits(f: const Frame&, prefer_above: bool, border: bool) -> Rect,bool {
    var a = popup_area(f,120,26,prefer_above);
    let draw = border && a.width > 3 && a.height > 3;
    if draw { a = inner(a,Margin { horizontal: 1, vertical: 1 }); }
    return a,draw;
}

fn popup_panel(f: Frame&, width: i64, height: i64, prefer_above: bool,
               border: bool, style: Style) -> Rect {
    let extra = if border { 2 } else { 0 };
    let a = popup_area(f,width+extra,height+extra,prefer_above);
    f.popup_area = a;
    if border { return bordered(f,a,"",style,style); }
    fill(f,a,style);
    a
}

fn popup_scroll(f: Frame&, rows: i64, height: i64, half_pages: i64) -> i64 {
    let step = max(1,height/2);
    let offset = min(max(0,rows-height),clamp(half_pages,0,rows)*step);
    // Keep only reachable half pages. Scrolling past the bottom must not
    // require additional Ctrl-u presses to leave the last page.
    f.popup_scrollable = rows > height;
    f.popup_pages = (offset+step-1)/step;
    offset
}
