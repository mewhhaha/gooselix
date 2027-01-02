// helix-term/src/commands.rs and commands/typed.rs -- views and buffers.
namespace editor;
import os;
import stdx.debug;
import core.history;
import core.selection;
import core.position;
import view.editor;
import view.files;
import view.writes;
import view.graphics;
import view.document;
import view.object_selections;
import view.jump;
import view.tree;
import stdx.path;
import term.commands.goto_file;
import term.commands.options;

fn report_unsaved(e: Editor&, ids: const i64[:], cmd: const u8[:]) {
    if ids.len == 0 { return; }
    if !contains(ids, e.doc) { switch(e, ids[0]); }
    var msg: u8[>..] = [];
    if cmd.len != 0 { format(msg, "'", cmd, "': "); }
    format(msg, ids.len, " unsaved buffer", if ids.len == 1 { "" } else { "s" }, " remaining: [");
    for id, i in ids {
        if i > 0 { msg.append(", "); }
        let name = e.docs[id].path;
        var short: u8[>..] = [];
        debug::quoted(msg, if name.len > 0 { path::display(name, e.cwd, short) } else { "[scratch]" });
    }
    msg.push(']');
    fail(e, msg);
}

fn unsaved(e: Editor&, cmd: const u8[:]) -> bool {
    var ids: i64[>..] = [];
    for doc, i in e.docs { if doc.active && hx::modified(doc.branch) { ids.push(i); } }
    report_unsaved(e, ids, cmd);
    return ids.len > 0;
}

// helix-term/src/compositor.rs::block_try_flush_writes. A failed save ends the
// command, even a forced one. A successful save leaves no message. Closing one
// buffer does not hold up input for the saves of others.
fn flush_saves(e: Editor&, cmd: const u8[:], id: i64 = -1) -> bool {
    if e.preparing.len == 0 && e.writes.len == 0 { return true; }
    var status: u8[>..] = [];
    status.append(e.status);
    let error = e.error;
    if !wait_for_saves(e, id) { explain(e, cmd); return false; }
    if error { fail(e, status); } else { message(e, status); }
    return true;
}

fn discard_view(e: Editor&, view: i64) {
    for &s in e.views { if s.view == view { release_state(s); } }
    clear_expansions(e, view);
    clear_jumps(e.jumps[view]);
    forget_visits(e, view, -1);
}

// Closing the last view counts changes that a save has yet to write. Commands
// for all views wait for the saves first.
fn close(e: Editor&, all: bool, force: bool, cmd: const u8[:] = "") {
    let last = e.tree.count <= 1;
    if last && !all && !force && unsaved(e, cmd) { return; }
    if cmd.len > 0 && !flush_saves(e, cmd) { return; }
    if all && !force && unsaved(e, cmd) { return; }
    if all || last { e.quit = true; return; }
    // Unlike a change of focus, closing a view keeps the mode. An insertion
    // into a document that is also open in the next view goes on there.
    let view = e.tree.focus;
    tui::remove(e.tree, view);
    let next = e.tree.nodes[e.tree.focus].doc;
    if next != e.doc { checkpoint(e); }
    discard_view(e, view);
    activate_in_mode(e, e.mode);
}

// Editor::close and Editor::close_document show another document without
// leaving Select or Insert mode.
fn activate_in_mode(e: Editor&, mode: Mode) {
    let view = e.tree.focus;
    activate(e, view, e.tree.nodes[view].doc);
    e.mode = mode;
}

// Drop the closed document from each pane's history first. A pane that
// has previously held another document returns to it. Otherwise close it.
fn close_buffer(e: Editor&, id: i64, force: bool) -> bool {
    if id < 0 || id >= e.docs.len || !e.docs[id].active { return true; }
    discard_formats(e, id);
    if !force && hx::modified(e.docs[id].branch) { return false; }
    if id == e.doc { save_view(e); }
    retire_document(e, id);
    for view in e.tree.nodes.len {
        if !tui::is_view(e.tree, view) || e.tree.nodes[view].doc != id { continue; }
        let previous = last_visit(e, view);
        if previous >= 0 {
            e.tree.nodes[view].doc = previous;
            mark_focused(e, previous);
            let index = state_index(e, view, previous);
            if index >= 0 { e.tree.nodes[view].vp = e.views[index].vp; }
            else { e.tree.nodes[view].vp = tui::Viewport {}; }
        } else {
            tui::remove(e.tree, view);
            discard_view(e, view);
        }
    }
    let mode = e.mode;
    if e.tree.count == 0 {
        var next = -1;
        for doc, i in e.docs { if doc.active { next = i; break; } }
        if next < 0 { next = new_scratch(e); }
        switch(e, next, tui::Split.Replace, false);
        mark_focused(e, next);
        e.mode = mode;
    } else if e.doc == id { activate_in_mode(e, mode); }
    return true;
}

fn cycle_buffer(e: Editor&, delta: i64) {
    var ids: i64[>..] = [];
    var pos = 0;
    for doc, i in e.docs {
        if doc.active {
            if i == e.doc { pos = ids.len; }
            ids.push(i);
        }
    }
    if ids.len > 0 { switch(e, ids[(pos+ids.len+delta%ids.len)%ids.len]); }
}

fn close_others(e: Editor&) {
    for node, i in e.tree.nodes {
        if node.view && i != e.tree.focus { discard_view(e, i); }
    }
    tui::only(e.tree);
}

fn show_last(e: Editor&, id: i64, missing: const u8[:]) {
    if id >= 0 { switch(e, id); } else { fail(e, missing); }
}

fn last_modified(e: const Editor&) -> i64 {
    for id in e.jumps[e.tree.focus].last_modified { if id >= 0 && id != e.doc { return id; } }
    -1
}

fn window_command(e: Editor&, command: keys::Window) {
    match command {
        Split w => { split_current(e, w.layout); },
        SplitNew w => { switch(e, new_scratch(e), w.layout); },
        Close => { close(e, false, false); },
        Only => { close_others(e); },
        Transpose => { tui::transpose(e.tree); },
        Next => { focus(e, tui::cycle(e.tree, true)); },
        Previous => { focus(e, tui::cycle(e.tree, false)); },
        Jump w => { focus(e, tui::neighbor(e.tree, w.toward)); },
        Swap w => { tui::swap_views(e.tree, tui::neighbor(e.tree, w.toward)); },
        LastAccessedFile => { show_last(e, last_visit(e, e.tree.focus), "no last accessed buffer"); },
        LastModifiedFile => { show_last(e, last_modified(e), "no last modified buffer"); },
        NextBuffer => { cycle_buffer(e, count(e)); },
        PreviousBuffer => { cycle_buffer(e, -count(e)); },
        OpenSelection w => { open_selection(e, w.layout); },
    }
}
