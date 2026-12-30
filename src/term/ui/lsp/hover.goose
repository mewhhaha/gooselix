// Port of helix-term/src/ui/lsp/hover.rs. Hover markdown has no title
// for a single provider. The viewport includes a margin on all sides.
namespace tui;
import std;
import term.ui.popup;

fn hover(f: Frame&, body: const u8[:], half_pages: i64 = 0) {
    if body.len == 0 { return; }
    let limit,draw = popup_limits(f,false,popup_border());
    if area(limit) == 0 { return; }
    var doc = Markdown {};
    var rows: TextLine[>..] = [];
    let padding = if limit.width > 2 && limit.height > 2 { 1 } else { 0 };
    let width = layout_markdown(f,doc,body,limit.width-2*padding,rows);
    let style = themed(f,"ui.popup");
    let a = popup_panel(f,width+2*padding,rows.len+2*padding,false,draw,style);
    let viewport = inner(a,Margin { horizontal: padding, vertical: padding });
    let offset = popup_scroll(f,rows.len+2*padding,a.height,half_pages);
    paragraph(f,viewport,doc.text,rows,offset,style,doc.spans);
    scrollbar(f,a,rows.len+2*padding,offset,style,draw,draw);
}
