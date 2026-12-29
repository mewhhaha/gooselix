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
import core.syntax.config;
import core.transaction;
import view.document;
import view.editor;
import view.register;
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
        reg::join(values,sep,line);
        var single = reg::Values {};
        reg::add(single,line);
        return write_register(e,name,single);
    }
    return write_register(e,name,values);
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
    var part: u8[>..] = [];
    for r,i in e.ranges {
        part.clear();
        let fragment = reg::get(values,i);
        if fragment.len > 0 && repeat > 268435456/fragment.len { fail(e,"Paste is too large"); return; }
        for _ in repeat { normalize_endings(fragment,eol(e.docs[e.doc]),part); }
        if action == Paste.Replace {
            if r.head != r.anchor { hx::change(t,hx::lo(r),hx::hi(r),part); }
            continue;
        }
        var pos = hx::cursor(e.text,r);
        if action == Paste.Before {
            pos = if lines { hx::line_start(e.text,hx::lo(r)) } else { hx::lo(r) };
        } else if action == Paste.After {
            let last = max(hx::lo(r),hx::prev_grapheme(e.text,hx::hi(r)));
            pos = if lines { hx::next_line(e.text,last) } else { hx::hi(r) };
        }
        let start = pos+t.offset;
        if e.mode == Mode.Normal {
            t.selection.push(hx::with_direction(hx::range(start,start+part.len),r.head >= r.anchor));
        }
        hx::change(t,pos,pos,part);
    }
    let _ = apply(e,t);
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
    if v.items.len == 0 { message(e,"Register is empty"); exit_select(e); return; }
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
    var data: u8[>..] = [];
    for r in e.ranges {
        data.clear();
        let s = hx::fragment(e.text,r);
        if cmd == "switch_case" { hx::switch_case(s,data); }
        if cmd == "switch_to_uppercase" { hx::to_upper_case(s,data); }
        if cmd == "switch_to_lowercase" { hx::to_lower_case(s,data); }
        hx::change(t,hx::lo(r),hx::hi(r),data);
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
    let doc .= e.docs[e.doc];
    var t = hx::Transaction {};
    let id = doc.language;
    let block_available = id >= 0 && syntax::LANGUAGES[id].block_start.len > 0;
    if cmd == "toggle_block_comments" || (cmd == "toggle_comments" && block_available && comment_token(doc).len == 0) {
        let left = if block_available { syntax::LANGUAGES[id].block_start } else { "/*" };
        let right = if block_available { syntax::LANGUAGES[id].block_end } else { "*/" };
        hx::toggle_block_comments(e.text,e.ranges,left,right,t);
    } else {
        let start = hx::line_start(e.text,hx::lo(e.ranges[e.primary]));
        let token = hx::get_comment_token(e.text,start,comment_tokens(doc));
        let leader = if token.len > 0 { token } else { comment_token(doc) };
        hx::toggle_line_comments(e.text,e.ranges,leader,t);
    }
    let _ = apply(e,t);
    exit_select(e);
}

fn join_selections(e: Editor&, select_space: bool) {
    var t = hx::Transaction {};
    let tokens = comment_tokens(e.docs[e.doc]);
    var previous = -1;
    for r in e.ranges {
        var start = hx::line_start(e.text,hx::lo(r));
        let last = hx::line_start(e.text,max(hx::lo(r),hx::prev_grapheme(e.text,hx::hi(r))));
        let stop = if start == last { hx::next_line(e.text,start) } else { last };
        var current = hx::get_comment_token(e.text,start,tokens);
        while start < stop {
            let from = hx::line_end(e.text,start);
            start = hx::next_line(e.text,start);
            if from == start || from <= previous { continue; }
            previous = from;
            let end = hx::line_end(e.text,start);
            var to = hx::skip_space(e.text,start,end);
            if to == e.text.len { to = start; }
            let token = hx::get_comment_token(e.text,start,tokens);
            if token.len > 0 {
                if token == current {
                    let after = to+token.len;
                    to = hx::skip_space(e.text,after,end);
                    if to == e.text.len { to = after; }
                }
                else { current = token; }
            }
            if select_space && to < end { t.selection.push(hx::point(from+t.offset)); }
            hx::change(t,from,to,if to < end { " " } else { "" });
        }
    }
    if t.selection.len > 0 { t.primary = 0; }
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
        if yank(e,name,single,find(cmd,"joined") >= 0,eol(e.docs[e.doc])) {
            var msg: u8[>..] = [];
            format(msg,"Yanked ",if single { 1 } else { e.ranges.len }," selection(s) to register ");
            push_utf8(msg,name);
            message(e,msg);
            exit_select(e);
        }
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
    else if cmd == "save_selection" { push_jump(e); }
    else { return false; }
    return true;
}
