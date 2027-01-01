// Port of helix-term/src/ui/popup.rs. Reserve the cursor row, choose an
// above/below placement and scroll overflowing documentation in half-pages.
namespace tui;
import std;
import tui.backend.protocol;
import tui.widgets.borders;
import tui.widgets.list;
import tui.widgets.reflow;
import tui.widgets.paragraph;
import term.ui.markdown;

// Popup::render starts with a cleared surface. Unset foregrounds on
// borders, dividers and plain text use the terminal's default color.
fn popup_style(f: const Frame&) -> Style {
    patch(base_style(),get_style(f.theme,"ui.popup"))
}

fn popup_area(f: const Frame&, width: i64, height: i64, prefer_above: bool,
              column: i64 = -1) -> Rect {
    // Popups occupy a compositor layer above both the status and
    // message rows. The last terminal row is available for content.
    let a = f.bounds;
    let rel_x = if column < 0 { max(0,f.cursor.x) } else { column };
    let rel_y = clamp(f.cursor.y,0,a.height);
    let above = rel_y;
    let below = max(0,a.height - rel_y - 1);
    let up = if prefer_above { above >= 6 } else { below < 6 };
    let w = min(clamp(width,0,120),max(0,a.width - 2));
    let h = min(clamp(height,0,26),if up { above } else { below });
    rect(min(rel_x,max(0,a.width - w - 2)),if up { rel_y - h } else { rel_y + 1 },w,h)
}

fn markdown_box(f: Frame&, a: Rect, title: const u8[:], doc: const Markdown&, half_pages: i64) {
    f.popup_area = a;
    if area(a) == 0 { return; }
    let style = popup_style(f);
    erase_edges(f,a);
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
    if title == "Variables" { text_popup(f,body,PopupKind.Variables); return; }
    if title == "Invalid regex" { text_popup(f,body,PopupKind.InvalidRegex); return; }
    if title == "shell" { shell_popup(f,body,half_pages); return; }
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
               border: bool, style: Style, kind: PopupKind = PopupKind.Hover) -> Rect {
    let extra = if border { 2 } else { 0 };
    // Popup::render_info keeps the initial column until the cursor
    // moves to another screen row, then follows its new position.
    let initial = f.popup_anchor.x < 0 || f.popup_kind != kind;
    if initial || f.popup_anchor.y != f.cursor.y {
        f.popup_anchor = f.cursor;
        if initial && kind == PopupKind.Shell { f.popup_anchor.x = 2; }
        // raw_regex_prompt passes an initial position on the status row.
        // Popup::render_info retains it only on a matching cursor row.
        if initial && kind == PopupKind.InvalidRegex && f.cursor.y == f.bounds.height-2 {
            f.popup_anchor.x = 0;
        }
    }
    let a = popup_area(f,width+extra,height+extra,prefer_above,f.popup_anchor.x);
    // Both handlers/signature_help.rs and handlers/completion.rs give
    // priority to the completion menu when the two popups overlap. They
    // look only as one of them opens, not when the cursor moves later.
    if kind == PopupKind.Signature && f.completion_visible && !(f.popup_beside_menu && !initial) &&
       intersects(a,f.completion_area) {
        return Rect {};
    }
    f.popup_kind = kind;
    f.popup_attached = true;
    f.popup_area = a;
    erase_edges(f,a);
    if border { return bordered(f,a,"",style,style); }
    fill(f,a,style);
    a
}

// commands/typed.rs::run_shell_command places a Popup<Markdown> at
// column two on the cursor row. The popup id "shell" is never a title.
fn shell_popup(f: Frame&, body: const u8[:], half_pages: i64) {
    let limit,draw = popup_limits(f,false,popup_border());
    if area(limit) == 0 || body.len == 0 { return; }
    var markdown: u8[>..] = [];
    markdown.append("```sh\n");
    markdown.append(body);
    markdown.append("\n```");
    var doc = Markdown {};
    var rows: TextLine[>..] = [];
    let width = layout_markdown(f,doc,markdown,max(0,limit.width-2),rows);
    let style = popup_style(f);
    let height = doc.measured_rows+2;
    let a = popup_panel(f,width+2,height,false,draw,style,PopupKind.Shell);
    let viewport = inner(a,Margin { horizontal: 1, vertical: 1 });
    let offset = popup_scroll(f,height,a.height,half_pages);
    paragraph(f,viewport,doc.text,rows,offset,style,doc.spans);
    scrollbar(f,a,height,offset,style,draw,draw);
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

// raw_regex_prompt and commands/dap.rs::dap_variables use Popup<Text>.
// Both display literal text, even when it contains Markdown syntax.
fn text_popup(f: Frame&, body: const u8[:], panel: PopupKind) {
    let limit,draw = popup_limits(f,false,popup_border());
    if area(limit) == 0 { return; }
    var lines: TextLine[>..] = [];
    // A lone space stands for variables of a frame without scopes.
    if panel != PopupKind.Variables || body != " " { item_lines(body,lines); }
    var spans: Highlight[>..] = [];
    let heading = get_style(f.theme,"ui.linenr.selected");
    let text = get_style(f.theme,"ui.text.focus");
    let kind = get_style(f.theme,"ui.text");
    var width = 0;
    for line in lines {
        let value = body[line.start..line.end];
        width = max(width,span_width(value));
        if panel != PopupKind.Variables { continue; }
        if starts_with(value,"▸ ") {
            spans.push(Highlight { start: line.start, end: line.end, style: heading, .. });
            continue;
        }
        let equal = find(value," = ");
        if equal < 0 {
            spans.push(Highlight { start: line.start, end: line.end, style: text, .. });
            continue;
        }
        let end = line.start+equal;
        let colon = find(value[..equal],": ");
        let name_end = if colon < 0 { end } else { line.start+colon };
        spans.push(Highlight { start: line.start, end: name_end, style: text, .. });
        if colon >= 0 {
            spans.push(Highlight { start: name_end+2, end: end, style: kind, .. });
        }
        spans.push(Highlight { start: end+3, end: line.end, style: text, .. });
    }
    let base = popup_style(f);
    let a = popup_panel(f,min(limit.width,width),min(limit.height,lines.len),false,draw,base,panel);
    var rows: TextLine[>..] = [];
    let _ = wrap_text(body,a.width,false,rows);
    paragraph(f,a,body,rows,0,base,spans);
    f.popup_pages = 0;
}
