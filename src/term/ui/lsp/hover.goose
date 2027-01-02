// Port of helix-term/src/ui/lsp/hover.rs. A provider heading remains
// fixed above the scrollable Markdown only for multi-server results.
namespace tui;
import std;
import term.ui.popup;

fn hover(f: Frame&, body: const u8[:], half_pages: i64 = 0, server: const u8[:] = "",
         index: i64 = 0, count: i64 = 1) {
    if body.len == 0 { return; }
    let limit, draw = popup_limits(f, false, popup_border());
    if area(limit) == 0 { return; }
    // Hover::required_size measures at least ten columns. A very narrow
    // compositor then clips that rectangle and reflows the visible text.
    let maximum = clamp(limit.width-2, 10, 120);
    let width = layout_markdown(f, body, maximum, true);
    var heading: u8[>..] = [];
    if count > 1 { format(heading, "[", clamp(index+1, 1, count), "/", count, "] ", server); }
    let extra = if count > 1 { 2 } else { 0 };
    let size = max(width, min(maximum, text_width(heading)))+2;
    let height = f.popup_height+2+extra;
    let style = popup_style(f);
    let a = popup_panel(f, size, height, false, draw, style);
    let viewport = inner(a, Margin { horizontal: 1, vertical: 1 });
    var narrow: TextLine[>..] = [];
    if viewport.width < width { let _ = markdown_rows(f.popup_text, viewport.width, narrow); }
    let rows = if viewport.width < width { narrow[..] } else { f.popup_rows[..] };
    let offset = popup_scroll(f, height, a.height, half_pages);
    if extra > 0 && viewport.height > 0 {
        let header = patch(style, patch(get_style(f.theme, "ui.text"), Style { add: BOLD, .. }));
        let _ = set_string(f, viewport.x, viewport.y, heading, viewport.width, header);
        if viewport.height > 1 {
            horizontal_rule(f, viewport.x, viewport.y+1, viewport.width, style);
        }
    }
    paragraph(f, clip_top(viewport, extra), f.popup_text, rows, offset, style, f.popup_spans);
    scrollbar(f, a, height, offset, style, draw, draw);
}
