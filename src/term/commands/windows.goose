// helix-term/src/commands.rs and commands/typed.rs -- views and buffers.
namespace editor;
import os;
import core.history;
import core.selection;
import core.position;
import view.editor;
import view.files;
import view.document;
import view.jump;
import view.tree;
import stdx.path;
import lsp.links;
import term.args;

fn unsaved(e: Editor&) -> bool {
    var names: u8[>..] = [];
    var first = -1;
    var n = 0;
    for doc,i in e.docs {
        if !doc.active || !hx::modified(doc.branch) { continue; }
        if first < 0 { first = i; }
        if n != 0 { names.append(", "); }
        names.append(if doc.path.len == 0 { "[scratch]" } else { path::relative(doc.path,e.cwd) });
        n += 1;
    }
    if n == 0 { return false; }
    if !dirty(e) { switch(e,first); }
    var msg: u8[>..] = [];
    format(msg,n," unsaved buffer(s) remaining: ",names);
    fail(e,msg);
    return true;
}

fn discard_view(e: Editor&, view: i64) {
    for &s in e.views { if s.view == view { release_state(s); } }
    clear_jumps(e.jumps[view]);
}

fn close(e: Editor&, all: bool, force: bool) {
    if all || e.tree.count <= 1 {
        if !force && unsaved(e) { return; }
        e.quit = true;
        return;
    }
    save_view(e);
    let view = e.tree.focus;
    tui::remove(e.tree,view);
    discard_view(e,view);
    activate(e,e.tree.focus,e.tree.nodes[e.tree.focus].doc);
}

fn alternative(e: const Editor&, modified: bool, except: i64) -> i64 {
    var best = -1;
    var rank = -1;
    for doc,id in e.docs {
        if !doc.active || id == except { continue; }
        let score = if modified { doc.last_edit } else { doc.last_access };
        if score > rank && (!modified || score > 0) { rank = score; best = id; }
    }
    return best;
}

fn close_buffer(e: Editor&, id: i64, force: bool) -> bool {
    if id < 0 || id >= e.docs.len || !e.docs[id].active { fail(e,"No such buffer"); return false; }
    if !force && hx::modified(e.docs[id].branch) { fail(e,"Buffer has unsaved changes"); return false; }
    var alt = alternative(e,false,id);
    if alt < 0 { alt = new_buffer(e,"",""); }
    if id == e.doc { switch(e,alt); }
    for &view in e.tree.nodes {
        if view.view && view.doc == id { view.doc = alt; }
    }
    for &s in e.views { if s.doc == id { release_state(s); } }
    for &list in e.jumps { forget_jumps(list,id); }
    unregister_file(e,id);
    release_text(e.docs[id]);
    e.docs[id].active = false;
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
        let id = if ends_with(cmd,"_new") { new_buffer(e,"","") } else { e.doc };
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
        let id = alternative(e,cmd == "goto_last_modified_file",e.doc);
        if id >= 0 { switch(e,id); } else { fail(e,"No other buffer"); }
    } else if cmd == "goto_next_buffer" || cmd == "goto_previous_buffer" {
        cycle_buffer(e,if cmd == "goto_next_buffer" { count(e) } else { -count(e) });
    } else if cmd == "goto_file" || cmd == "goto_file_vsplit" || cmd == "goto_file_hsplit" {
        open_selection(e,if ends_with(cmd,"vsplit") { 1 } else if ends_with(cmd,"hsplit") { 2 } else { 0 });
    } else { return false; }
    return true;
}
