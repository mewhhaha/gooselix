// helix-term/src/commands.rs and commands/typed.rs -- views and buffers.
namespace editor;
import os;
import json;
import core.history;
import core.selection;
import core.position;
import view.editor;
import view.files;
import view.graphics;
import view.document;
import view.jump;
import view.tree;
import stdx.path;
import lsp.links;
import term.args;

fn report_unsaved(e: Editor&, ids: const i64[:], cmd: const u8[:]) {
    if ids.len == 0 { return; }
    if !contains(ids,e.doc) { switch(e,ids[0]); }
    var msg: u8[>..] = [];
    if cmd.len != 0 { format(msg,"'",cmd,"': "); }
    format(msg,ids.len," unsaved buffer",if ids.len == 1 { "" } else { "s" }," remaining: [");
    for id,i in ids {
        if i > 0 { msg.append(", "); }
        let name = e.docs[id].path;
        json::format_string(msg,if name.len > 0 { path::relative(name,e.cwd) } else { "[scratch]" });
    }
    msg.push(']');
    fail(e,msg);
}

fn unsaved(e: Editor&, cmd: const u8[:]) -> bool {
    var ids: i64[>..] = [];
    for doc,i in e.docs { if doc.active && hx::modified(doc.branch) { ids.push(i); } }
    report_unsaved(e,ids,cmd);
    return ids.len > 0;
}

fn discard_view(e: Editor&, view: i64) {
    for &s in e.views { if s.view == view { release_state(s); } }
    clear_jumps(e.jumps[view]);
    forget_visits(e,view,-1);
}

fn close(e: Editor&, all: bool, force: bool, cmd: const u8[:] = "") {
    if all || e.tree.count <= 1 {
        if !force && unsaved(e,cmd) { return; }
        e.quit = true;
        return;
    }
    save_view(e);
    let view = e.tree.focus;
    tui::remove(e.tree,view);
    discard_view(e,view);
    activate(e,e.tree.focus,e.tree.nodes[e.tree.focus].doc);
}

// Drop the closed document from each pane's history first. A pane that
// has previously held another document returns to it. Otherwise close it.
fn close_buffer(e: Editor&, id: i64, force: bool) -> bool {
    if id < 0 || id >= e.docs.len || !e.docs[id].active { return true; }
    if !force && hx::modified(e.docs[id].branch) { return false; }
    if id == e.doc { save_view(e); }
    retire_document(e,id);
    for view in e.tree.nodes.len {
        if !tui::is_view(e.tree,view) || e.tree.nodes[view].doc != id { continue; }
        let previous = last_visit(e,view);
        if previous >= 0 {
            e.tree.nodes[view].doc = previous;
            let index = state_index(e,view,previous);
            if index >= 0 { e.tree.nodes[view].vp = e.views[index].vp; }
            else { e.tree.nodes[view].vp = tui::Viewport {}; }
        } else {
            tui::remove(e.tree,view);
            discard_view(e,view);
        }
    }
    if e.tree.count == 0 {
        var next = -1;
        for doc,i in e.docs { if doc.active { next = i; break; } }
        if next < 0 { next = new_scratch(e); }
        switch(e,next,0,false);
    } else if e.doc == id {
        let view = e.tree.focus;
        activate(e,view,e.tree.nodes[view].doc);
    }
    return true;
}

fn cycle_buffer(e: Editor&, delta: i64) {
    var ids: i64[>..] = [];
    var pos = 0;
    for doc,i in e.docs {
        if doc.active {
            if i == e.doc { pos = ids.len; }
            ids.push(i);
        }
    }
    if ids.len > 0 { switch(e,ids[(pos+ids.len+delta%ids.len)%ids.len]); }
}

fn open_selection(e: Editor&, split: i64) {
    let path_name = e.docs[e.doc].path;
    var dest: u8[>..] = [];
    let r = e.ranges[e.primary];
    if e.service_active && svc::document_link(hx::lo(r),hx::hi(r),split) { return; }
    let name,pos = cli::parse_file(trim(hx::fragment(e.text,r)));
    if name.len == 0 { return; }
    if starts_with(name,"file://") { dest.append(name[7..]); }
    else if starts_with(name,"~/") || name[0] == '/' || path_name.len == 0 { dest.append(name); }
    else { path::join(path::parent(path_name),name,dest); }
    let _ = open_path(e,dest,pos,split);
}

fn windows(e: Editor&, cmd: const u8[:]) -> bool {
    if cmd == "vsplit" || cmd == "hsplit" || cmd == "vsplit_new" || cmd == "hsplit_new" {
        let id = if ends_with(cmd,"_new") { new_scratch(e) } else { e.doc };
        switch(e,id,if cmd[0] == 'v' { 1 } else { 2 });
    } else if cmd == "wclose" { close(e,false,false); }
    else if cmd == "wonly" {
        for node,i in e.tree.nodes {
            if node.view && i != e.tree.focus { discard_view(e,i); }
        }
        tui::only(e.tree);
    } else if cmd == "transpose_view" { tui::transpose(e.tree); }
    else if cmd == "rotate_view" || cmd == "rotate_view_reverse" {
        for _ in count(e)%max(1,e.tree.count) { focus(e,tui::cycle(e.tree,cmd == "rotate_view")); }
    } else if starts_with(cmd,"jump_view_") { focus(e,tui::neighbor(e.tree,cmd[10..])); }
    else if starts_with(cmd,"swap_view_") { tui::swap_views(e.tree,tui::neighbor(e.tree,cmd[10..])); }
    else if cmd == "goto_last_accessed_file" || cmd == "goto_last_modified_file" {
        let view = e.tree.focus;
        let modified = cmd == "goto_last_modified_file";
        var id = -1;
        if modified {
            for other in e.jumps[view].last_modified {
                if other >= 0 && other != e.doc { id = other; break; }
            }
        } else { id = last_visit(e,view); }
        if id >= 0 { switch(e,id); }
        else { fail(e,if modified { "no last modified buffer" } else { "no last accessed buffer" }); }
    } else if cmd == "goto_next_buffer" || cmd == "goto_previous_buffer" {
        cycle_buffer(e,if cmd == "goto_next_buffer" { count(e) } else { -count(e) });
    } else if cmd == "goto_file" || cmd == "goto_file_vsplit" || cmd == "goto_file_hsplit" {
        open_selection(e,if ends_with(cmd,"vsplit") { 1 } else if ends_with(cmd,"hsplit") { 2 } else { 0 });
    } else { return false; }
    return true;
}
