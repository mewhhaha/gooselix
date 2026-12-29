// Port of helix-term/src/ui/picker.rs. Filtering stays in the picker model.
// The renderer receives the already matched rows plus the unfiltered count.
namespace tui;
import std;
import core.line_ending;
import tui.layout;
import tui.widgets.table;
import tui.widgets.borders;
import term.ui.overlay;
import term.ui.prompt;

fn render_picker(f: Frame&, a: Rect, title: const u8[:], query: const u8[:],
                 items: const u8[:], selected: i64, total: i64, cursor: i64) {
    if area(a) == 0 { return; }
    var rows: TextLine[>..] = [];
    item_lines(items, rows);
    let border = themed(f, "ui.background.separator");
    let list = if a.width >= 6 && a.height >= 5 { bordered(f,a,title,f.base,border) } else { a };
    var count: u8[>..] = [];
    format(count, rows.len, "/", max(rows.len,total));
    let padding = if list.width > 4 { 1 } else { 0 };
    let input = rect(list.x + padding,list.y,list.width - 2 * padding,1);
    let count_width = if input.width > count.len + 2 { count.len + 1 } else { 0 };
    prompt_line(f,clip_right(input,count_width),"",query,if cursor < 0 { query.len } else { cursor },f.base);
    if count_width > 0 { let _ = set_right(f,input,count,f.base); }
    if list.height > 1 { horizontal_rule(f,list.x,list.y + 1,list.width,border); }
    let body = clip_top(list,2);
    table(f,body,items,rows,selected,query,true);
}

fn render_preview(f: Frame&, a: Rect, path: const u8[:], text: const u8[:], line: i64) {
    let content = bordered(f,a,path,f.base,themed(f,"ui.background.separator"));
    if area(content) == 0 { return; }
    if text.len == 0 {
        let middle = rect(content.x,content.y + content.height / 2,content.width,1);
        let _ = set_centered(f,middle,"[empty]",themed(f,"ui.text.inactive"));
        return;
    }
    let start = max(0,line - content.height / 2);
    var pos = hx::line_pos(text,start);
    for i in content.height {
        if pos >= text.len { break; }
        let end = hx::line_end(text,pos);
        let r = rect(content.x,content.y + i,content.width,1);
        let style = if i + start == line { themed(f,"ui.highlight") } else { f.base };
        fill(f,r,style);
        let _ = set_string(f,r.x,r.y,text[pos..end],r.width,style);
        pos = hx::next_grapheme(text,end);
    }
}

fn picker(f: Frame&, title: const u8[:], query: const u8[:], items: const u8[:],
          selected: i64, total: i64 = -1, cursor: i64 = -1, preview: const u8[:] = "",
          preview_path: const u8[:] = "", preview_line: i64 = -1) {
    let a = overlaid(f.bounds);
    if a.width > 72 && (preview.len > 0 || preview_path.len > 0) {
        let halves: Constraint[2] = [
            Constraint.Ratio { numerator: 1, denominator: 2 },
            Constraint.Ratio { numerator: 1, denominator: 2 }
        ];
        var parts: Rect[>..] = [];
        split_area(a,true,halves,parts);
        render_picker(f,parts[0],title,query,items,selected,total,cursor);
        render_preview(f,parts[1],preview_path,preview,preview_line);
    } else { render_picker(f,a,title,query,items,selected,total,cursor); }
}
