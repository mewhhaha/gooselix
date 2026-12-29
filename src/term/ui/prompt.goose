// Port of helix-term/src/ui/prompt.rs. Both the picker input and the
// command line scroll by whole graphemes and leave one cell for the caret.
namespace tui;
import std;
import core.graphemes;
import tui.text;
import tui.buffer;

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

fn message(f: Frame&, text: const u8[:], error: bool = false, pending: const u8[:] = "") {
    if f.bounds.height == 0 { return; }
    let line = rect(0,f.bounds.height-1,f.bounds.width,1);
    fill(f,line,f.base);
    let style = if error { themed(f,"error") } else { f.base };
    let width = if pending.len > 0 { max(0,line.width - 15) } else { line.width };
    let _ = set_string(f,line.x,line.y,text,width,style);
    if pending.len > 0 { let _ = set_string(f,width,line.y,pending,line.width-width,f.base); }
}
