// helix-term/src/commands/typed.rs -- file, window and directory commands.
namespace editor;
import os;
import stdx.debug;
import core.chars;
import core.history;
import core.position;
import core.selection;
import core.transaction;
import stdx.path;
import loader.runtime;
import lsp.services;
import view.document;
import view.editor;
import view.files;
import view.writes;
import view.workspace;
import view.register;
import term.args;
import term.picker;
import term.commands.windows;
import term.commands.options;
import term.commands.movement;

let TUTOR: const u8[:] = embed_file("../../../runtime/tutor");

// Both --tutor and :tutor open the first runtime copy like an ordinary
// document. Preserve its encoding, language, selection and any unsaved
// changes, then detach its path so a simple :write cannot modify it.
fn open_tutor(e: Editor&, reason: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    if !runtime::locate("tutor",file) {
        let id = new_buffer(e,"",TUTOR);
        if id < 0 { return false; }
        switch(e,id);
        return true;
    }
    if !open_path(e,file,0,reason) { return false; }
    if e.service_active { svc::closed(file); }
    let workspace = remember_workspace(e,"");
    let doc .= e.docs[e.doc];
    doc.path.clear();
    doc.workspace = workspace;
    doc.last_disk = path::Metadata { mtime:time_ns(), .. };
    doc.readonly = false;
    e.synced_doc = -1;
    e.hidden_changed = true;
    true
}

// helix-view/src/editor.rs::DIR_STACK_CAP. pushd records the old
// directory even if the subsequent change fails. Keep the newest ten.
fn change_directory(e: Editor&, cmd: const u8[:], dest: const u8[:]) {
    if cmd == "push-directory" {
        if e.dirs.len == 10 { remove_at(e.dirs,0); }
        let entry .= e.dirs.push(Directory {});
        entry.name.append(e.cwd);
    }
    var supplied: u8[>..] = [];
    if cmd == "pop-directory" {
        if e.dirs.len == 0 { fail(e,"Stack is empty"); return; }
        let previous = e.dirs.pop();
        supplied.append(previous.name);
    } else if dest == "-" {
        if e.last_cwd.len == 0 { command_error(e,cmd,"No previous working directory"); return; }
        supplied.append(e.last_cwd);
    } else { path::expand_tilde(dest,supplied); }
    var name: u8[>..] = [];
    var message: u8[>..] = [];
    if supplied.len == 0 { name.append(e.cwd); }
    else if !path::canonicalize(supplied,name) {
        if !contains(supplied,0) { command_error(e,cmd,"Invalid directory"); return; }
        format(message,"Could not change working directory to '",supplied,"': ",path::UNEXPECTED_NUL);
        command_error(e,cmd,message);
        return;
    }
    let rc = path::set_working_dir(name);
    if rc < 0 {
        format(message,"Could not change working directory to '",supplied,"': ");
        path::os_error(message,rc);
        command_error(e,cmd,message);
        return;
    }
    e.config_changed = true;
    e.last_cwd.clear();
    e.last_cwd.append(e.cwd);
    e.cwd.clear();
    e.cwd.append(name);
    var root: u8[>..] = [];
    path::workspace(e.cwd,root);
    if e.root != root {
        e.root.clear();
        e.root.append(root);
        e.root_changed = true;
        e.local_trust = false;
        e.server_trust = false;
    }
    clear_status(e);
    format(e.status,"Current working directory is now ",e.cwd);
}

fn show_directory(e: Editor&) {
    var msg: u8[>..] = [];
    format(msg,"Current working directory is ",e.cwd);
    if path::metadata(e.cwd).exists { message(e,msg); }
    else { msg.append(" (deleted)"); fail(e,msg); }
}

fn show_directories(e: Editor&) {
    if e.dirs.len == 0 { fail(e,"Stack is empty"); return; }
    clear_status(e);
    for back in e.dirs.len {
        if back > 0 { e.status.push(' '); }
        e.status.append(e.dirs[e.dirs.len-1-back].name);
    }
}

fn find_buffer(e: const Editor&, name: const u8[:]) -> i64 {
    for doc,i in e.docs {
        if !doc.active || doc.path.len == 0 { continue; }
        var short: u8[>..] = [];
        if path::same_components(doc.path,name) || path::same_components(path::display(doc.path,e.cwd,short),name) { return i; }
    }
    return -1;
}

fn close_buffers(e: Editor&, name: const u8[:], args: const reg::Values&, force: bool, skip_visible: bool) {
    let cmd = if force { name[..name.len-1] } else { name };
    var targets: i64[>..] = [];
    if cmd == "buffer-close" {
        if args.items.len == 0 { targets.push(e.doc); }
        var missing: u8[>..] = [];
        for _,i in args.items {
            let name = reg::get(args,i);
            let id = find_buffer(e,name);
            if id >= 0 { targets.push(id); }
            else {
                if missing.len == 0 { missing.append("cannot close non-existent buffers: "); }
                else { missing.append(", "); }
                format(missing,"'",name,"'");
            }
        }
        if missing.len > 0 { fail(e,missing); }
    } else {
        for doc,i in e.docs {
            if !doc.active || (cmd == "buffer-close-others" && i == e.doc) { continue; }
            if skip_visible {
                var shown = false;
                for node in e.tree.nodes { if node.view && node.doc == i { shown = true; break; } }
                if shown { continue; }
            }
            targets.push(i);
        }
    }
    for id in targets { if !flush_saves(e,name,id) { return; } }
    var modified: i64[>..] = [];
    for id in targets { if !close_buffer(e,id,force) { modified.push(id); } }
    report_unsaved(e,modified,name);
}

fn read_into_selection(e: Editor&, file: const u8[:]) {
    var name: u8[>..] = [];
    let valid = path::canonicalize(file,name);
    if valid && !wait_for_saves(e,-1,name) { return; }
    var text: u8[>..] = [];
    var enc: u8[>..] = [];
    var bom = false;
    let doc = e.docs[e.doc];
    let meta = path::metadata(name);
    if !valid || !path::regular(meta) {
        var path_arg: u8[>..] = [];
        path::expand_tilde(file,path_arg);
        var err: u8[>..] = [];
        err.append("path is not a file: ");
        debug::quoted(err,path_arg);
        command_error(e,"read",err);
        return;
    }
    if !read_document(e,name,meta,doc.encoding,text,enc,bom) {
        var err: u8[>..] = [];
        format(err,"error ",if unix::hx_access(name,4) < 0 { "opening" } else { "reading" }," file: ",e.status);
        command_error(e,"read",err);
        return;
    }
    var t = hx::Transaction {};
    for r in e.ranges {
        let p = r.head;
        hx::change(t,p,p,text);
    }
    let _ = apply(e,t);
}

fn typed_files(e: Editor&, name: const u8[:], args: const reg::Values&, format_on_save: bool,
               code_actions: bool, skip_visible: bool) -> bool {
    let force = ends_with(name,"!");
    let cmd = if force { name[..name.len-1] } else { name };
    let arg = reg::get(args,0);
    if cmd == "quit" || cmd == "quit-all" || cmd == "cquit" {
        if cmd == "cquit" {
            // Rust parses i32 with a fallback of one. Store it before
            // checking for unsaved buffers so a later quit retains it.
            let n,ok = parse_int(arg);
            e.exit_code = if ok && n >= -2147483648 && n <= 2147483647 { n as i32 } else { 1 };
        }
        close(e,cmd != "quit",force,name);
    } else if cmd == "write" || cmd == "write-quit" || cmd == "write-buffer-close" ||
              cmd == "exit" || cmd == "update" {
        let needed = (cmd != "exit" && cmd != "update") || dirty(e);
        let supplied = args.items.len > 0;
        let background = cmd == "write" || cmd == "update";
        // write_buffer_close resolves its target using the paths at
        // submission. The new name only takes effect when the save finishes.
        let closing = cmd == "write-buffer-close";
        let target = if closing && arg.len > 0 { find_buffer(e,arg) } else { e.doc };
        let success = !needed || save(e,arg,force,format_on_save,code_actions,background,name,supplied);
        if !success {
            let untitled = !supplied && e.docs[e.doc].path.len == 0;
            // Commands that wait on the write report failures through
            // the prompt. Standalone :write errors arrive asynchronously.
            if !background && !untitled && e.error {
                var msg: u8[>..] = [];
                format(msg,"'",name,"': ",e.status);
                e.status.clear();
                e.status.append(msg);
            }
            // The job that formats and saves only shows that there is no path.
            if background || !untitled || !format_on_save || !e.config.auto_format { return true; }
        }
        if cmd == "write-quit" || cmd == "exit" {
            if success { clear_status(e); }
            close(e,false,force && cmd == "write-quit",name);
        }
        if closing {
            if success { clear_status(e); }
            if target < 0 {
                var msg: u8[>..] = [];
                format(msg,"cannot close non-existent buffers: '",arg,"'");
                fail(e,msg);
            } else if !close_buffer(e,target,false) { report_unsaved(e,[target],name); }
        }
    } else if cmd == "write-all" || cmd == "write-quit-all" {
        if save_all(e,force,format_on_save,true,code_actions,cmd == "write-all") && cmd == "write-quit-all" { close(e,true,force,name); }
    } else if cmd == "new" || cmd == "hsplit-new" || cmd == "vsplit-new" {
        let split = if cmd == "new" { 0 } else if cmd[0] == 'h' { 2 } else { 1 };
        switch(e,new_scratch(e),split);
    } else if cmd == "open" || cmd == "vsplit" || cmd == "hsplit" {
        let split = if cmd == "open" { 0 } else if cmd[0] == 'h' { 2 } else { 1 };
        if args.items.len == 0 && split != 0 { split_current(e,split); }
        for _,i in args.items {
            let file,pos = cli::parse_file(reg::get(args,i));
            var path_name: u8[>..] = [];
            if !path::canonicalize(file,path_name) {
                command_error(e,cmd,if contains(file,0) { path::UNEXPECTED_NUL } else { IRREGULAR_FILE });
                break;
            }
            if path::directory(path_name) {
                // In Helix directory callbacks are pushed on the compositor
                // after the other files have opened. Retain the split action.
                var directory: u8[>..] = [];
                path::expand_tilde(file,directory);
                queue_directory(e,directory,split,false);
                continue;
            }
            if !resolve_pending_path(e,path_name) { break; }
            let id = load_document(e,path_name);
            if id < 0 { explain(e,cmd); break; }
            switch(e,id,split);
            select(e,hx::point(hx::pos_at_coords(active_text(e),pos,true,e.docs[id].revision)));
            center_jump(e);
        }
    } else if cmd == "buffer-next" || cmd == "buffer-previous" {
        cycle_buffer(e,if cmd == "buffer-next" { 1 } else { -1 });
    } else if cmd == "buffer-close" || cmd == "buffer-close-others" || cmd == "buffer-close-all" {
        close_buffers(e,name,args,force,skip_visible);
    } else if cmd == "tutor" {
        var reason: u8[>..] = [];
        if !open_tutor(e,reason) && reason.len > 0 { command_error(e,cmd,reason); }
    }
    else if cmd == "move" { let _ = move_file(e,arg,force); }
    else if cmd == "read" { read_into_selection(e,arg); }
    else if cmd == "reload" { if wait_for_saves(e,e.doc) && !reload(e) { explain(e,cmd); } }
    else if cmd == "reload-all" {
        // Each view of a reloaded buffer then follows its cursor.
        var loaded: bool[>..] = [];
        var visit = begin_visit(e);
        for i in e.docs.len {
            loaded.push(e.docs[i].path.len == 0);
            if !e.docs[i].active || loaded[i] { continue; }
            visit_document(e,visit,i);
            if wait_for_saves(e,i) { loaded[i] = reload(e); }
        }
        finish_visit(e,visit);
        for &node,id in e.tree.nodes {
            if tui::is_view(e.tree,id) && loaded[node.doc] { node.vp.refresh = tui::ViewRefresh.Ensure; }
        }
    } else if cmd == "encoding" {
        if !set_encoding(e,arg,args.items.len > 0) { command_error(e,cmd,"unknown encoding"); }
    } else if cmd == "show-directory" { show_directory(e); }
    else if cmd == "show-directory-stack" { show_directories(e); }
    else if cmd == "change-current-directory" || cmd == "push-directory" || cmd == "pop-directory" {
        change_directory(e,cmd,arg);
    } else if cmd == "config-open" || cmd == "log-open" || cmd == "config-open-workspace" {
        var file: u8[>..] = [];
        if cmd == "config-open-workspace" { path::join(e.root,".helix/config.toml",file); }
        else { file.append(if cmd == "config-open" { e.config.config_file[..] } else { e.config.log_file[..] }); }
        var reason: u8[>..] = [];
        if !open_path(e,file,0,reason) && reason.len > 0 { command_error(e,cmd,reason); }
    } else { return false; }
    return true;
}
