// Port of helix-term/src/ui/prompt.rs. Both the picker input and the
// command line scroll by whole graphemes and leave one cell for the caret.
namespace tui;
import std;
import core.graphemes;
import tui.text;
import tui.buffer;
import tui.widgets.borders;
import tui.widgets.paragraph;
import term.ui.text;

fn prompt_line(f: Frame&, line: Rect, prefix: const u8[:], text: const u8[:],
               cursor: i64, style: Style) {
    if area(line) == 0 { return; }
    fill(f,line,style);
    let used = set_string(f,line.x,line.y,prefix,line.width-1,style);
    let input = clip_left(line,used);
    let pos = clamp(cursor,0,text.len);
    var first = pos;
    var width = 0;
    while first > 0 {
        let prev = hx::prev_grapheme(text,first);
        let columns = hx::grapheme_width(text,prev,0,4);
        if width + columns >= input.width { break; }
        first = prev;
        width += columns;
    }
    let _ = set_string(f,input.x,input.y,text[first..],input.width,style);
    let column = min(input.width-1,text_width(text[first..pos]));
    set_cursor(f,input.x+column,input.y,BAR);
}

fn prompt(f: Frame&, prefix: const u8[:], text: const u8[:], cursor: i64) {
    if f.bounds.height == 0 { return; }
    prompt_line(f,rect(0,f.bounds.height-1,f.bounds.width,1),prefix,text,cursor,f.base);
}

// KeyEvent::key_sequence_format displays a single grapheme as itself
// and brackets longer key names, including "space" and modifier chords.
fn pending_keys(out: u8[>..]&, prefix: const u8[:], sticky: const u8[:] = "") {
    if prefix == sticky { return; }
    var start = 0;
    if sticky.len > 0 && starts_with(prefix,sticky) && prefix[sticky.len] == ' ' {
        start = sticky.len+1;
    }
    for p in start..prefix.len+1 {
        if p < prefix.len && prefix[p] != ' ' { continue; }
        let key = prefix[start..p];
        if key.len > 0 {
            if hx::next_grapheme(key,0,true) == key.len { out.append(key); }
            else { format(out,"<",key,">"); }
        }
        start = p+1;
    }
}

fn message(f: Frame&, text: const u8[:], error: bool = false, pending: const u8[:] = "",
           restricted: bool = false, recording: i64 = -1) {
    if f.bounds.height == 0 { return; }
    let line = rect(0,f.bounds.height-1,f.bounds.width,1);
    // A tall keymap help panel can extend to this row.
    let style = if error { themed(f,"error") } else { f.base };
    let used = set_string(f,line.x,line.y,text,line.width,style);
    if line.width-used <= 15 { return; }
    let badge = patch(f.base,Style { fg: INDEXED+3, add: BOLD, .. });
    var edge = right(line);
    if recording >= 0 {
        var label: u8[>..] = [];
        label.push('[');
        push_utf8(label,recording);
        label.push(']');
        edge -= 3;
        let _ = set_string(f,edge,line.y,label,3,badge);
    }
    if restricted {
        edge -= 3;
        let _ = set_string(f,edge,line.y,"[⚠]",3,badge);
    }
    if pending.len > 0 {
        var first = pending.len;
        var width = 0;
        while first > 0 {
            let prev = hx::prev_grapheme(pending,first,true);
            width += hx::grapheme_width(pending,prev,0,4,first);
            if width > 15 { break; }
            first = prev;
        }
        let _ = set_string(f,max(0,edge-15),line.y,pending[first..],min(edge,15),f.base);
    }
}

// Command completion is column-major. Selecting past the last visible
// entry replaces the whole grid, preserving the prompt and its caret.
fn prompt_suggestions(f: Frame&, items: const u8[:], selected: i64,
                      documentation: const u8[:] = "") {
    let a = clip_bottom(f.bounds,1);
    if area(a) == 0 { return; }
    var rows: TextLine[>..] = [];
    item_lines(items,rows);
    var longest = 30;
    for row in rows { longest = max(longest,row.end-row.start); }
    let columns = max(1,a.width / longest);
    let col_width = (a.width-columns) / columns;
    let height = min(min(10,a.height),(rows.len+columns-1) / columns);
    let top = bottom(a) - height;
    if height > 0 {
        let page = columns * height;
        let offset = max(0,selected) / page * page;
        let normal = themed(f,"ui.menu");
        let active = patch(normal,get_style(f.theme,"ui.menu.selected"));
        fill(f,rect(a.x,top,a.width,height),normal);
        for i in offset..min(rows.len,offset+page) {
            let row = rows[i];
            let x = a.x + (i-offset) / height * (1+col_width);
            let y = top + (i-offset) % height;
            let _ = set_string(f,x,y,items[row.start..row.end],max(0,col_width-1),
                               if i == selected { active } else { normal });
        }
    }
    if documentation.len == 0 || top < 3 || a.width < 5 { return; }
    let width = min(90,a.width);
    let _ = plain_layout(documentation,width-4,rows);
    let h = min(top,rows.len+2);
    let style = themed(f,"ui.help");
    let box = bordered(f,rect(a.x,top-h,width,h),"",style,style);
    plain_text(f,clip_right(clip_left(box,1),1),documentation,rows,style);
}
