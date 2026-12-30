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
    if ch == 'w' || ch == 'W' {
        hx::textobject_words(active_text(e),e.ranges,around,ch == 'W');
    } else if ch == 'p' {
        hx::textobject_paragraphs(active_text(e),e.ranges,around,n,e.docs[e.doc].revision);
    } else if ch == 't' || ch == 'f' || ch == 'a' || ch == 'c' || ch == 'T' || ch == 'e' || ch == 'x' {
        if syntax {
            for &r in e.ranges { r = hx::textobject_syntax(active_text(e),r,ch,around,e.docs[e.doc].revision); }
        }
    } else if ch == 'm' || ch >= 128 || !hx::char_is_word(ch) || ch == '_' {
        let code = if ch == 'm' { -1 } else { ch };
        if syntax {
            for &r in e.ranges {
                r = hx::textobject_pair_syntax(active_text(e),r,code,around,n,e.docs[e.doc].revision);
            }
        } else { hx::textobject_pairs(active_text(e),e.ranges,code,around,n); }
    }
    normalize(e);
}

fn prepare_surround(e: Editor&, ch: i64, preview: bool) -> bool {
    e.surround_positions.clear();
    let code = if ch == 'm' { -1 } else { ch };
    let doc = e.docs[e.doc];
    let err = hx::surround_positions(active_text(e),e.ranges,code,count(e),e.surround_positions,doc.language>=0,doc.revision);
    if err.len > 0 { fail(e,err); return false; }
    if preview {
        e.surround_saved.clear();
        e.surround_saved.append(e.ranges);
        e.surround_primary = e.primary;
        e.surround_revision = doc.revision;
        e.ranges.clear();
        for p in e.surround_positions { e.ranges.push(hx::point(p)); }
        e.primary *= 2;
        normalize(e);
    }
    return true;
}

fn restore_surround(e: Editor&) -> bool {
    let valid = e.docs[e.doc].revision == e.surround_revision && e.surround_saved.len > 0;
    if valid {
        e.ranges.clear();
        e.ranges.append(e.surround_saved);
        e.primary = e.surround_primary;
    }
    e.surround_saved.clear();
    e.surround_revision = -1;
    return valid;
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
        if cmd == "surround_replace" {
            if !restore_surround(e) { return; }
        } else if !prepare_surround(e,ch,false) { return; }
        // Keep each pair's direction until prepare() sorts the transaction.
        for pos,i in e.surround_positions {
            hx::change(t,pos,hx::next_char(active_text(e),pos),if i%2 == 0 { open } else { close });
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
    if !hx::contains_selection(e.ranges,e.history.ranges[state.start..state.start+state.count]) {
        e.syntax_stack.clear();
        return false;
    }
    hx::restore(e.history,state,e.ranges,e.primary);
    return true;
}

fn syntax_command(e: Editor&, cmd: const u8[:]) -> bool {
    let syntax = e.docs[e.doc].language >= 0;
    let extend = e.mode == Mode.Select;
    if cmd == "match_brackets" {
        if syntax {
            for &r in e.ranges {
                let pos = hx::cursor(active_text(e),r);
                let dest = hx::find_matching_bracket_fuzzy(active_text(e),pos,e.docs[e.doc].revision);
                if dest >= 0 { r = hx::put_cursor(active_text(e),r,dest,extend); }
            }
        } else { hx::match_brackets_plaintext(active_text(e),e.ranges,extend); }
    } else if cmd == "move_parent_node_end" || cmd == "extend_parent_node_end" ||
              cmd == "move_parent_node_start" || cmd == "extend_parent_node_start" ||
              (cmd == "smart_tab" && tab_jumps(e)) {
        if !syntax { return true; }
        for &r in e.ranges {
            r = hx::move_parent_node_end(active_text(e),r,!ends_with(cmd,"start"),starts_with(cmd,"extend"),e.docs[e.doc].revision);
        }
    } else if cmd == "select_all_children" || cmd == "select_all_siblings" {
        if !syntax { return true; }
        hx::select_children(active_text(e),e.ranges,e.primary,cmd == "select_all_siblings",e.docs[e.doc].revision);
    } else if cmd == "expand_selection" || cmd == "shrink_selection" ||
              cmd == "select_next_sibling" || cmd == "select_prev_sibling" {
        if !syntax { return true; }
        if cmd == "shrink_selection" && restore_expansion(e) { return true; }
        var original: hx::Range[>..] = [];
        if cmd == "expand_selection" { original.append(e.ranges); }
        for &r in e.ranges {
            if cmd == "expand_selection" { r = hx::expand_selection(active_text(e),r,e.docs[e.doc].revision); }
            else if cmd == "shrink_selection" { r = hx::shrink_selection(active_text(e),r,e.docs[e.doc].revision); }
            else { r = hx::select_sibling(active_text(e),r,cmd == "select_next_sibling",e.docs[e.doc].revision); }
        }
        if original.len > 0 && original[..] != e.ranges[..] {
            e.syntax_stack.push(hx::snapshot(e.history,original,e.primary));
        }
    } else if starts_with(cmd,"goto_next_") || starts_with(cmd,"goto_prev_") {
        let code = object_key(cmd[10..]);
        if code < 0 { return false; }
        if !syntax { message(e,"Syntax-tree is not available in current buffer"); return true; }
        push_jump(e);
        let delta = if starts_with(cmd,"goto_next_") { count(e) } else { -count(e) };
        for &r in e.ranges {
            let next = hx::goto_object(active_text(e),r,code,delta,e.docs[e.doc].revision);
            if extend { r = hx::range(r.anchor,if next.head < r.anchor { next.anchor } else { next.head }); }
            else { r = hx::with_direction(next,delta > 0); }
        }
    } else { return false; }
    normalize(e);
    return true;
}
