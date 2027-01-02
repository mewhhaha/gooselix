// helix-term/src/commands.rs -- text objects, match mode and tree motions.
namespace editor;
import std;
import core.chars;
import core.match_brackets;
import core.object;
import core.selection;
import core.surround;
import core.textobject;
import core.transaction;
import view.document;
import view.editor;
import view.object_selections;
import term.commands.edit;
import term.commands.insert;

fn select_object(e: Editor&, ch: i64, around: bool, n: i64) {
    let syntax = has_syntax(e.docs[e.doc]);
    if ch == 'w' || ch == 'W' {
        hx::textobject_words(active_text(e), e.ranges, around, ch == 'W');
    } else if ch == 'p' {
        hx::textobject_paragraphs(active_text(e), e.ranges, around, n, e.docs[e.doc].revision);
    } else if ch == 't' || ch == 'f' || ch == 'a' || ch == 'c' || ch == 'T' || ch == 'e' || ch == 'x' {
        if syntax {
            hx::textobject_syntax(active_text(e), e.ranges, ch, around, e.docs[e.doc].revision);
        }
    } else if ch == 'm' || ch >= 128 || !hx::char_is_word(ch) || ch == '_' {
        let code = if ch == 'm' { -1 } else { ch };
        if syntax {
            hx::textobject_pair_syntax(active_text(e), e.ranges, code, around, n, e.docs[e.doc].revision);
        } else { hx::textobject_pairs(active_text(e), e.ranges, code, around, n); }
    }
    normalize(e);
}

fn prepare_surround(e: Editor&, ch: i64, preview: bool) -> bool {
    e.surround_positions.clear();
    let code = if ch == 'm' { -1 } else { ch };
    let doc = e.docs[e.doc];
    let err = hx::surround_positions(active_text(e), e.ranges, code, count(e), e.surround_positions, has_syntax(doc), doc.revision);
    if err.len > 0 { fail(e, err); return false; }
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
    true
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
    valid
}

// What goes around a selection for a character. Nothing for a negative one.
fn surround_texts(e: const Editor&, ch: i64, open: u8[>..]&, close: u8[>..]&) {
    if ch == '\n' {
        open.append(eol(e.docs[e.doc]));
        close.append(open);
    } else if ch >= 0 {
        let a, b = hx::get_pair(ch);
        push_utf8(open, a);
        push_utf8(close, b);
    }
}

fn add_surround(e: Editor&, ch: i64) {
    var t = hx::Transaction {};
    var open: u8[>..] = [];
    var close: u8[>..] = [];
    surround_texts(e, ch, open, close);
    for r in e.ranges {
        let start = t.offset+hx::lo(r);
        hx::change(t, hx::lo(r), hx::lo(r), open);
        hx::change(t, hx::hi(r), hx::hi(r), close);
        t.selection.push(hx::with_direction(hx::range(start, hx::hi(r)+t.offset), r.head >= r.anchor));
    }
    let _ = apply(e, t);
    exit_select(e);
}

fn delete_surround(e: Editor&, ch: i64) {
    if prepare_surround(e, ch, false) { change_surround(e, -1); }
}

// The pairs were shown before the new character was typed.
fn replace_surround(e: Editor&, ch: i64) {
    if restore_surround(e) { change_surround(e, ch); }
}

fn change_surround(e: Editor&, ch: i64) {
    var t = hx::Transaction {};
    var open: u8[>..] = [];
    var close: u8[>..] = [];
    surround_texts(e, ch, open, close);
    // Keep each pair's direction until prepare() sorts the transaction.
    for pos, i in e.surround_positions {
        hx::change(t, pos, hx::next_char(active_text(e), pos), if i%2 == 0 { open } else { close });
    }
    let _ = apply(e, t);
    exit_select(e);
}

fn object_key(name: const u8[:]) -> i64, bool {
    if name == "function" { return 'f', true; }
    if name == "class" { return 't', true; }
    if name == "comment" { return 'c', true; }
    if name == "parameter" { return 'a', true; }
    if name == "test" { return 'T', true; }
    if name == "entry" { return 'e', true; }
    if name == "xml_element" { return 'x', true; }
    return 0, false;
}

fn expand_selection(e: Editor&) {
    var original: hx::Range[>..] = [];
    original.append(e.ranges);
    hx::expand_selection(active_text(e), e.ranges, e.docs[e.doc].revision);
    if original[..] != e.ranges[..] { remember_expansion(e, original, e.primary); }
}

fn goto_object(e: Editor&, ch: i64, delta: i64) {
    push_jump(e);
    var found: hx::Range[>..] = [];
    found.append(e.ranges);
    hx::goto_object(active_text(e), found, ch, delta, e.docs[e.doc].revision);
    for &r, i in e.ranges {
        let next = found[i];
        r = if e.mode != Mode.Select { hx::with_direction(next, delta > 0) }
            else { hx::range(r.anchor, if next.head < r.anchor { next.anchor } else { next.head }) };
    }
}

fn is_parent_motion(cmd: const u8[:]) -> bool {
    (starts_with(cmd, "move_parent_node_") || starts_with(cmd, "extend_parent_node_")) &&
        (ends_with(cmd, "_start") || ends_with(cmd, "_end"))
}

fn syntax_command(e: Editor&, cmd: const u8[:]) -> bool {
    let syntax = has_syntax(e.docs[e.doc]);
    let revision = e.docs[e.doc].revision;
    if cmd == "match_brackets" {
        let extend = e.mode == Mode.Select;
        if syntax { hx::match_brackets(active_text(e), e.ranges, extend, revision); }
        else { hx::match_brackets_plaintext(active_text(e), e.ranges, extend); }
    } else if is_parent_motion(cmd) || (cmd == "smart_tab" && tab_jumps(e)) {
        if !syntax { return true; }
        hx::move_parent_node_end(active_text(e), e.ranges, !ends_with(cmd, "start"), starts_with(cmd, "extend"), revision);
    } else if cmd == "select_all_children" || cmd == "select_all_siblings" {
        if !syntax { return true; }
        hx::select_children(active_text(e), e.ranges, e.primary, cmd == "select_all_siblings", revision);
    } else if cmd == "select_next_sibling" || cmd == "select_prev_sibling" {
        if !syntax { return true; }
        hx::select_sibling(active_text(e), e.ranges, cmd == "select_next_sibling", revision);
    } else if cmd == "expand_selection" {
        if !syntax { return true; }
        expand_selection(e);
    } else if cmd == "shrink_selection" {
        if restore_expansion(e) || !syntax { return true; }
        hx::shrink_selection(active_text(e), e.ranges, revision);
    } else if starts_with(cmd, "goto_next_") || starts_with(cmd, "goto_prev_") {
        let ch, known = object_key(cmd[10..]);
        guard known else { return false; }
        if !syntax { message(e, "Syntax-tree is not available in current buffer"); return true; }
        goto_object(e, ch, if starts_with(cmd, "goto_next_") { count(e) } else { -count(e) });
    } else { return false; }
    normalize(e);
    true
}
