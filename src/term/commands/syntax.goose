// helix-term/src/commands.rs -- text objects, match mode and tree motions.
namespace editor;
import std;
import core.chars;
import core.history;
import core.match_brackets;
import core.object;
import core.selection;
import core.surround;
import core.textobject;
import core.transaction;
import view.document;
import view.editor;
import term.commands.edit;
import term.commands.insert;

fn select_object(e: Editor&, ch: i64, around: bool, n: i64) {
    let syntax = e.docs[e.doc].language >= 0;
    for &r in e.ranges {
        if ch == 'w' || ch == 'W' { r = hx::textobject_word(e.text,r,around,ch == 'W'); }
        else if ch == 'p' { r = hx::textobject_paragraph(e.text,r,around,n); }
        else if ch == 't' || ch == 'f' || ch == 'a' || ch == 'c' || ch == 'T' || ch == 'e' || ch == 'x' {
            if syntax { r = hx::textobject_syntax(e.text,r,ch,around,e.docs[e.doc].revision); }
        } else if ch == 'm' || ch >= 128 || !hx::char_is_word(ch) || ch == '_' {
            let code = if ch == 'm' { -1 } else { ch };
            if syntax { r = hx::textobject_pair_syntax(e.text,r,code,around,n); }
            else { r = hx::textobject_pair(e.text,r,code,around,n); }
        }
    }
    normalize(e);
}

fn surround(e: Editor&, cmd: const u8[:], ch: i64, target: i64 = -1) {
    var t = hx::Transaction {};
    var open: u8[>..] = [];
    var close: u8[>..] = [];
    let new_ch = if cmd == "surround_add" { ch } else { target };
    if new_ch == '\n' {
        open.append(eol(e.docs[e.doc]));
        close.append(open);
    } else if new_ch >= 0 {
        let a,b = hx::get_pair(new_ch);
        push_utf8(open,a);
        push_utf8(close,b);
    }
    if cmd == "surround_add" {
        for r in e.ranges {
            let start = t.offset+hx::lo(r);
            hx::change(t,hx::lo(r),hx::lo(r),open);
            hx::change(t,hx::hi(r),hx::hi(r),close);
            t.selection.push(hx::with_direction(hx::range(start,hx::hi(r)+t.offset),r.head >= r.anchor));
        }
    } else {
        var positions: i64[>..] = [];
        let code = if ch == 'm' { -1 } else { ch };
        let ok = if e.docs[e.doc].language >= 0 {
            hx::get_surround_pos_syntax(e.text,e.ranges,code,count(e),positions)
        } else { hx::get_surround_pos(e.text,e.ranges,code,count(e),positions) };
        if !ok { fail(e,"Could not find matching surround"); return; }
        for pos,i in positions {
            hx::change(t,pos,hx::next_char(e.text,pos),if i%2 == 0 { open } else { close });
        }
    }
    let _ = apply(e,t);
    exit_select(e);
}

fn object_key(name: const u8[:]) -> i64 {
    if name == "function" { return 'f'; }
    if name == "class" { return 't'; }
    if name == "comment" { return 'c'; }
    if name == "parameter" { return 'a'; }
    if name == "test" { return 'T'; }
    if name == "entry" { return 'e'; }
    if name == "xml_element" { return 'x'; }
    return -1;
}

fn restore_expansion(e: Editor&) -> bool {
    if e.syntax_stack.len == 0 { return false; }
    let state = e.syntax_stack.pop();
    var i = 0;
    for r in e.history.ranges[state.start..state.start+state.count] {
        while i < e.ranges.len && hx::hi(e.ranges[i]) < hx::hi(r) { i += 1; }
        if i >= e.ranges.len || !hx::contains_range(e.ranges[i],r) {
            e.syntax_stack.clear();
            return false;
        }
    }
    hx::restore(e.history,state,e.ranges,e.primary);
    return true;
}

fn syntax_command(e: Editor&, cmd: const u8[:]) -> bool {
    let syntax = e.docs[e.doc].language >= 0;
    let extend = e.mode == Mode.Select;
    if cmd == "match_brackets" {
        for &r in e.ranges {
            let pos = hx::cursor(e.text,r);
            let dest = if syntax { hx::find_matching_bracket_fuzzy(e.text,pos) }
                else { hx::find_matching_bracket_plaintext(e.text,pos) };
            if dest >= 0 { r = hx::put_cursor(e.text,r,dest,extend); }
        }
    } else if cmd == "move_parent_node_end" || cmd == "extend_parent_node_end" ||
              cmd == "move_parent_node_start" || cmd == "extend_parent_node_start" ||
              (cmd == "smart_tab" && tab_jumps(e)) {
        if !syntax { return true; }
        for &r in e.ranges {
            r = hx::move_parent_node_end(e.text,r,!ends_with(cmd,"start"),starts_with(cmd,"extend"));
        }
    } else if cmd == "select_all_children" || cmd == "select_all_siblings" {
        if !syntax { return true; }
        hx::select_children(e.text,e.ranges,e.primary,cmd == "select_all_siblings");
    } else if cmd == "expand_selection" || cmd == "shrink_selection" ||
              cmd == "select_next_sibling" || cmd == "select_prev_sibling" {
        if !syntax { return true; }
        if cmd == "shrink_selection" && restore_expansion(e) { return true; }
        var original: hx::Range[>..] = [];
        if cmd == "expand_selection" { original.append(e.ranges); }
        for &r in e.ranges {
            if cmd == "expand_selection" { r = hx::expand_selection(e.text,r); }
            else if cmd == "shrink_selection" { r = hx::shrink_selection(e.text,r); }
            else { r = hx::select_sibling(e.text,r,cmd == "select_next_sibling"); }
        }
        if original.len > 0 && original[..] != e.ranges[..] {
            e.syntax_stack.push(hx::snapshot(e.history,original,e.primary));
        }
    } else if starts_with(cmd,"goto_next_") || starts_with(cmd,"goto_prev_") {
        let code = object_key(cmd[10..]);
        if code < 0 { return false; }
        if !syntax { return true; }
        let delta = if starts_with(cmd,"goto_next_") { count(e) } else { -count(e) };
        for &r in e.ranges {
            let next = hx::goto_object(e.text,r,code,delta,e.docs[e.doc].revision);
            if next == r { continue; }
            if extend { r = hx::range(r.anchor,if next.head < r.anchor { next.anchor } else { next.head }); }
            else { r = hx::with_direction(next,delta > 0); }
        }
    } else { return false; }
    normalize(e);
    return true;
}
