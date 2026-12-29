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
import term.ui.preview;
import term.ui.document;
import term.ui.syntax;
import core.syntax;
import core.chars;
import core.graphemes;
import core.selection;

fn render_picker(f: Frame&, a: Rect, title: const u8[:], query: const u8[:],
                 items: const u8[:], selected: i64, total: i64, cursor: i64, matched: i64) {
    if area(a) == 0 { return; }
    let border = themed(f,"ui.background.separator");
    let list = if a.width >= 6 && a.height >= 5 { bordered(f,a,title,f.base,border) } else { a };
    let body = clip_top(list,2);
    let n = if matched >= 0 { matched } else if items.len == 0 { 0 }
            else { hx::line_count(items) - (if ends_with(items,"\n") { 1 } else { 0 }) };
    var count: u8[>..] = [];
    format(count,n,"/",max(n,total));
    let padding = if list.width > 4 { 1 } else { 0 };
    let input = rect(list.x+padding,list.y,list.width-2*padding,1);
    let count_width = if input.width > count.len+2 { count.len+1 } else { 0 };
    prompt_line(f,clip_right(input,count_width),"",query,if cursor < 0 { query.len } else { cursor },f.base);
    if count_width > 0 { let _ = set_right(f,input,count,f.base); }
    if list.height > 1 { horizontal_rule(f,list.x,list.y+1,list.width,border); }
    if area(body) == 0 { return; }
    // Page matching remains O(visible rows) even with a very large file
    // list. Retain the absolute offset for mouse activation.
    let offset = list_bounds(f,body,n,selected,true);
    var rows: TextLine[>..] = [];
    var p = hx::line_pos(items,offset);
    while p < items.len && rows.len < body.height {
        let end = hx::line_end(items,p);
        rows.push(TextLine { start: p, end: end, .. });
        p = hx::next_grapheme(items,end);
    }
    let paths = starts_with(title,"Files") || starts_with(title,"Explorer");
    table_page(f,body,items,rows,selected,query,true,paths);
}

fn directory_preview(f: Frame&, area: Rect, text: const u8[:]) {
    let truncated = ends_with(text,pick::TRUNCATED_DIRECTORY_PREVIEW);
    let height = area.height - (if truncated { 1 } else { 0 });
    var pos = 0;
    for i in height {
        if pos >= text.len { break; }
        let end = hx::line_end(text,pos);
        let name = text[pos..end];
        if name == pick::TRUNCATED_DIRECTORY_PREVIEW { break; }
        let style = if ends_with(name,"/") { themed(f,"ui.text.directory") } else { f.base };
        let _ = set_string(f,area.x,area.y+i,name,area.width,style);
        pos = hx::next_grapheme(text,end);
    }
    if truncated {
        let _ = set_string(f,area.x,bottom(area)-1,pick::TRUNCATED_DIRECTORY_PREVIEW,
                           area.width,themed(f,"ui.text.inactive"));
    }
}

fn preview_message(f: Frame&, a: Rect, text: const u8[:]) {
    let line = rect(a.x,a.y+a.height/2,a.width,1);
    let _ = set_centered(f,line,text,themed(f,"ui.text.inactive"));
}

var preview_serial: i64 = 4611686018427387904;

fn render_preview(f: Frame&, a: Rect, path: const u8[:], text: const u8[:],
                  line: i64, options: const Options&) {
    let inner = bordered(f,a,path,f.base,themed(f,"ui.background.separator"));
    let content = clip_left(clip_right(inner,1),1);
    if area(content) == 0 { return; }
    if line == pick::PREVIEW_DIRECTORY { directory_preview(f,content,text); return; }
    if line == pick::PREVIEW_PLACEHOLDER { preview_message(f,content,text); return; }
    if text.len == 0 { preview_message(f,content,"[empty]"); return; }
    var opts = options;
    opts.language.clear();
    opts.cursor_smear = false;
    opts.follow_cursor = false;
    opts.ruler = 0;
    let language = syntax::detect(path,text);
    if language >= 0 {
        opts.language.append(syntax::language_name(language));
        opts.tab_width = max(1,syntax::LANGUAGES[language].tab_width);
    }
    // Preview identities are distinct from real document revisions. Do
    // not use a file path alone as a key: open documents can be modified.
    let native = text.len <= 1048576;
    if native {
        if f.preview_source != text {
            preview_serial += 1;
            f.preview_revision = preview_serial;
            f.preview_source.clear();
            f.preview_source.append(text);
        }
        opts.revision = f.preview_revision;
    } else { opts.revision = -1; }
    let target = max(0,line);
    var row = max(0,target-content.height/2);
    var pos = hx::line_pos(text,row);
    let no_hints: Inlay[0] = [];
    var rows: VisualLine[>..] = [];
    var center = 0;
    while pos < text.len {
        let end = hx::line_end(text,pos);
        if row == target { center = rows.len; }
        let limit = max(4096,content.width*content.height*16);
        let clipped = if end-pos > limit { hx::floor_grapheme(text,pos+limit) } else { end };
        format_line(rows,text,row,pos,clipped,content.width,opts,no_hints);
        if row >= target && rows.len >= center+content.height { break; }
        pos = hx::next_grapheme(text,end);
        row += 1;
    }
    if rows.len == 0 || target > rows[rows.len-1].line {
        preview_message(f,content,"<Invalid file location>");
        return;
    }
    let first = max(0,center-content.height/2);
    let last = min(rows.len,first+content.height);
    var cache = LineCache {};
    f.syntax_spans.clear();
    highlight_document(f,path,text,rows[first].line_start,min(text.len,rows[last-1].end),cache,opts,native);
    var highlight = get_style(f.theme,"ui.highlight");
    if highlight == (Style {}) { highlight = get_style(f.theme,"ui.selection"); }
    for visual,i in rows[first..last] {
        if visual.line == line {
            set_style(f,rect(content.x,content.y+i,content.width,1),highlight);
        }
    }
    let ctx = ViewContext { body: content, gutter: 0, left: 0, cursor: -1,
                            current_row: target, current_col: 0, matching: -1,
                            focused: false, primary: 0, insert: false,
                            paint: document_paint(f,opts,"normal"), preview: true };
    var empty: hx::Range[>..] = [];
    draw_document(f,text,empty,rows[first..last],ctx,opts);
    f.syntax_spans.clear();
}

fn picker(f: Frame&, title: const u8[:], query: const u8[:], items: const u8[:],
          selected: i64, total: i64 = -1, cursor: i64 = -1, preview: const u8[:] = "",
          preview_path: const u8[:] = "", preview_line: i64 = -1, options: Options = Options {},
          matched: i64 = -1) {
    let a = overlaid(f.bounds);
    if a.width > 72 && (preview.len > 0 || preview_path.len > 0) {
        let left = rect(a.x,a.y,a.width/2,a.height);
        render_picker(f,left,title,query,items,selected,total,cursor,matched);
        render_preview(f,clip_left(a,left.width),preview_path,preview,preview_line,options);
    } else { render_picker(f,a,title,query,items,selected,total,cursor,matched); }
}
