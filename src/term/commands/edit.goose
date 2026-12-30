// helix-term/src/commands.rs -- operations on the selected text.
namespace editor;
import std;
import core.case_conversion;
import core.chars;
import core.comment;
import core.graphemes;
import core.history;
import core.line_ending;
import core.position;
import core.selection;
import core.comment.dispatch;
import core.transaction;
import view.document;
import view.editor;
import view.register;
import platform.linux;
import term.commands.insert;

fn exit_select(e: Editor&) {
    if e.mode == Mode.Select { e.mode = Mode.Normal; }
}

fn yank(e: Editor&, name: i64, primary_only: bool, joined: bool, sep: const u8[:]) -> bool {
    var values = reg::Values {};
    if primary_only { reg::add(values,hx::fragment(e.text,e.ranges[e.primary])); }
    else { for r in e.ranges { reg::add(values,hx::fragment(e.text,r)); } }
    if joined {
        var line: u8[>..] = [];
        let limit = unix::document_limit();
        for _,i in values.items {
            let item = reg::get(values,i);
            let extra = if line.len > 0 { sep.len } else { 0 };
            if item.len+extra > limit-line.len { fail(e,reg::SIZE_ERROR); return false; }
            if extra > 0 { line.append(sep); }
            line.append(item);
        }
        var single = reg::Values {};
        reg::add(single,line);
        return write_register(e,name,single);
    }
    return write_register(e,name,values);
}

fn yank_to_register(e: Editor&, name: i64, primary: bool, joined: bool, sep: const u8[:]) {
    if !yank(e,name,primary,joined,sep) { return; }
    var msg: u8[>..] = [];
    if primary { msg.append("yanked primary selection"); }
    else {
        if joined { msg.append("joined and "); }
        format(msg,"yanked ",e.ranges.len,if e.ranges.len == 1 { " selection" } else { " selections" });
    }
    msg.append(" to register ");
    push_utf8(msg,name);
    message(e,msg);
}

fn linewise(e: const Editor&) -> bool {
    for r in e.ranges {
        let start = hx::lo(r);
        let end = hx::hi(r);
        if start != hx::line_start(e.text,start) || !contains(e.text[start..end],'\n') { return false; }
        if end < e.text.len && e.text[end-1] != '\n' { return false; }
    }
    return true;
}

fn delete_selection(e: Editor&, edit: bool, save: bool) {
    if save && !yank(e,selected_register(e,e.config.yank_register),false,false,"") { return; }
    let whole = edit && linewise(e);
    var t = hx::Transaction {};
    for r in e.ranges { hx::delete(t,hx::lo(r),hx::hi(r)); }
    if !apply(e,t) { return; }
    if whole { open_lines(e,false,false); }
    else if edit { e.mode = Mode.Insert; }
    else { exit_select(e); }
}

enum Paste { Before, After, Cursor, Replace }

fn normalized_length(src: const u8[:], newline: const u8[:]) -> i64 {
    var size = src.len;
    for b,i in src {
        if b == '\n' {
            let removed = if i > 0 && src[i-1] == '\r' { 2 } else { 1 };
            size += newline.len-removed;
        }
    }
    return size;
}

fn normalize_endings(src: const u8[:], newline: const u8[:], out: u8[>..]&) {
    var start = 0;
    for b,i in src {
        if b == '\n' {
            let end = if i > start && src[i-1] == '\r' { i-1 } else { i };
            out.append(src[start..end]);
            out.append(newline);
            start = i+1;
        }
    }
    out.append(src[start..]);
}

fn paste(e: Editor&, values: const reg::Values&, action: Paste, repeat: i64) {
    if values.items.len == 0 { return; }
    if e.mode == Mode.Insert { checkpoint(e); }
    var lines = false;
    for _,i in values.items {
        if ends_with(reg::get(values,i),"\n") { lines = true; break; }
    }
    var t = hx::Transaction {};
    t.budget = edit_budget(e,action != Paste.Replace);
    var part: u8[>..] = [];
    let newline = eol(e.docs[e.doc]);
    var line = hx::LineCursor {};
    var last = -1;
    for r,i in e.ranges {
        if action == Paste.Replace && r.head == r.anchor { continue; }
        // Normalize a register item once, including the last item reused
        // by any extra cursors. Check the aggregate size before repeating.
        let item = min(i,values.items.len-1);
        if item != last {
            last = item;
            let fragment = reg::get(values,item);
            let width = normalized_length(fragment,newline);
            if !hx::edit_fits(t,repeat*width) { break; }
            part.clear();
            normalize_endings(fragment,newline,part);
        } else if !hx::edit_fits(t,repeat*part.len) { break; }
        let a = t.data.len;
        hx::repeat_bytes(t.data,part,repeat);
        if action == Paste.Replace {
            hx::change_from(t,hx::lo(r),hx::hi(r),a);
            continue;
        }
        var pos = hx::cursor(e.text,r);
        if action != Paste.Cursor {
            pos = if action == Paste.Before { hx::lo(r) } else { hx::hi(r) };
            if lines {
                let at = if action == Paste.Before { pos } else { max(hx::lo(r),hx::prev_grapheme(e.text,pos)) };
                let _ = hx::seek_line(e.text,line,at,e.docs[e.doc].revision);
                pos = if action == Paste.Before { line.start } else { min(line.lf+1,e.text.len) };
            }
        }
        let start = pos+t.offset;
        if e.mode == Mode.Normal {
            t.selection.push(hx::with_direction(hx::range(start,start+t.data.len-a),r.head >= r.anchor));
        }
        hx::change_from(t,pos,pos,a);
    }
    if !apply(e,t) { return; }
    checkpoint(e);
    exit_select(e);
}

fn paste_text(e: Editor&, text: const u8[:]) {
    var v = reg::Values {};
    reg::add(v,text);
    paste(e,v,if e.mode == Mode.Normal { Paste.Before } else { Paste.Cursor },count(e));
}

fn paste_register(e: Editor&, name: i64, action: Paste) {
    var v = reg::Values {};
    read_register(e,name,v);
    if v.items.len == 0 { exit_select(e); return; }
    paste(e,v,action,count(e));
}

fn replace_char(e: Editor&, ch: i64) {
    var t = hx::Transaction {};
    var data: u8[>..] = [];
    for r in e.ranges {
        data.clear();
        var pos = hx::lo(r);
        while pos < hx::hi(r) {
            if ch == '\n' { data.append(eol(e.docs[e.doc])); }
            else { push_utf8(data,ch); }
            pos = hx::next_grapheme(e.text,pos);
        }
        hx::change(t,hx::lo(r),pos,data);
    }
    let _ = apply(e,t);
    exit_select(e);
}

fn transform_case(e: Editor&, cmd: const u8[:]) {
    var t = hx::Transaction {};
    for r in e.ranges {
        let a = t.data.len;
        let s = hx::fragment(e.text,r);
        if cmd == "switch_case" { hx::switch_case(s,t.data); }
        if cmd == "switch_to_uppercase" { hx::to_upper_case(s,t.data); }
        if cmd == "switch_to_lowercase" { hx::to_lower_case(s,t.data); }
        hx::change_from(t,hx::lo(r),hx::hi(r),a);
    }
    let _ = apply(e,t);
    exit_select(e);
}

fn reorder(e: Editor&, cmd: const u8[:]) {
    let len = e.ranges.len;
    let n = min(len,count(e));
    let reverse = cmd == "reverse_selection_contents";
    if reverse && n%2 == 0 { return; }
    let delta = if ends_with(cmd,"forward") { n } else { -n };
    var t = hx::Transaction {};
    for r,i in e.ranges {
        let index = if reverse { len-1-i } else { (i+len-delta)%len };
        hx::change(t,hx::lo(r),hx::hi(r),hx::fragment(e.text,e.ranges[index]));
    }
    let primary = if reverse { len-1-e.primary } else { (e.primary+len+delta)%len };
    e.primary = primary;
    let _ = apply(e,t);
}

fn toggle_comments(e: Editor&, cmd: const u8[:]) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e,false);
    hx::toggle_comments(e.text,e.ranges,e.primary,cmd,e.docs[e.doc].language,t,e.docs[e.doc].revision);
    let _ = apply(e,t);
    exit_select(e);
}

fn join_selections(e: Editor&, select_space: bool) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e,false);
    hx::join_selections(e.text,e.ranges,e.docs[e.doc].language,select_space,t,e.docs[e.doc].revision);
    let _ = apply(e,t);
}

fn align_selections(e: Editor&) {
    let tab = e.docs[e.doc].tab_width;
    var widths: i64[>..] = [];
    var coords: hx::Position[>..] = [];
    var prev = -1;
    var index = 0;
    var offset = 0;
    for r in e.ranges {
        let p = hx::visual_coords_at_pos(e.text,r.head,tab,e.docs[e.doc].revision);
        if p.row != hx::line_number(e.text,r.anchor,e.docs[e.doc].revision) { fail(e,"align cannot work with multi line selections"); return; }
        if p.row != prev { index = 0; offset = 0; prev = p.row; }
        if widths.len == index { widths.push(0); }
        widths[index] = max(widths[index],p.col-offset);
        coords.push(p);
        offset = p.col;
        index += 1;
    }
    for i in 1..widths.len { widths[i] += widths[i-1]; }
    var t = hx::Transaction {};
    var spaces: u8[>..] = [];
    prev = -1;
    for p,i in coords {
        if p.row != prev { index = 0; offset = 0; prev = p.row; }
        let n = max(0,widths[index]-p.col-offset);
        spaces.resize(n,' ');
        let pos = hx::lo(e.ranges[i]);
        hx::change(t,pos,pos,spaces);
        offset += n;
        index += 1;
    }
    let _ = apply(e,t);
}

fn edit_command(e: Editor&, cmd: const u8[:]) -> bool {
    if starts_with(cmd,"delete_selection") || starts_with(cmd,"change_selection") {
        delete_selection(e,starts_with(cmd,"change"),!ends_with(cmd,"_noyank"));
    } else if starts_with(cmd,"yank") && cmd != "yank_diagnostic" {
        var name = selected_register(e,e.config.yank_register);
        if ends_with(cmd,"clipboard") { name = if find(cmd,"primary") >= 0 { '*' } else { '+' }; }
        let single = find(cmd,"main") >= 0;
        yank_to_register(e,name,single,find(cmd,"joined") >= 0,eol(e.docs[e.doc]));
        exit_select(e);
    } else if starts_with(cmd,"paste_") || cmd == "replace_with_yanked" || starts_with(cmd,"replace_selections_with_") {
        var name = selected_register(e,e.config.yank_register);
        if find(cmd,"clipboard") >= 0 { name = if find(cmd,"primary") >= 0 { '*' } else { '+' }; }
        paste_register(e,name,if ends_with(cmd,"after") { Paste.After } else if ends_with(cmd,"before") { Paste.Before } else { Paste.Replace });
    } else if cmd == "switch_case" || cmd == "switch_to_uppercase" || cmd == "switch_to_lowercase" { transform_case(e,cmd); }
    else if cmd == "toggle_comments" || cmd == "toggle_line_comments" || cmd == "toggle_block_comments" { toggle_comments(e,cmd); }
    else if cmd == "join_selections" || cmd == "join_selections_space" { join_selections(e,cmd == "join_selections_space"); }
    else if cmd == "align_selections" { align_selections(e); }
    else if starts_with(cmd,"rotate_selection_contents") || cmd == "reverse_selection_contents" { reorder(e,cmd); }
    else if cmd == "undo" || cmd == "redo" || cmd == "earlier" || cmd == "later" {
        travel(e,if cmd == "undo" || cmd == "earlier" { -count(e) } else { count(e) },cmd == "earlier" || cmd == "later");
    } else if cmd == "jump_forward" || cmd == "jump_backward" { jump(e,if cmd == "jump_forward" { count(e) } else { -count(e) }); }
    else if cmd == "save_selection" { push_jump(e); message(e,"Selection saved to jumplist"); }
    else { return false; }
    return true;
}
