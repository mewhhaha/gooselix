// helix-term/src/commands/typed.rs -- file, window and directory commands.
namespace editor;
import os;
import core.chars;
import core.history;
import core.position;
import core.selection;
import core.transaction;
import platform.linux;
import stdx.path;
import view.document;
import view.editor;
import view.files;
import view.writes;
import view.register;
import term.args;
import term.commands.windows;
import term.commands.options;
import term.commands.movement;

let TUTOR: const u8[:] = embed_file("../../../runtime/tutor");

fn change_directory(e: Editor&, cmd: const u8[:], dest: const u8[:]) {
    var name: u8[>..] = [];
    var last = -1;
    if cmd == "pop-directory" {
        if e.dirs.len == 0 { fail(e,"Directory stack is empty"); return; }
        last = path::last_separator(e.dirs,0);
        name.append(e.dirs[last+1..]);
    } else if !path::canonicalize(dest,name) { fail(e,"Invalid directory"); return; }
    if unix::hx_chdir(name) != 0 { fail(e,"Could not change directory"); return; }
    if cmd == "push-directory" {
        if e.dirs.len > 0 { e.dirs.push(0); }
        e.dirs.append(e.cwd);
    }
    if cmd == "pop-directory" { e.dirs.pop_n(e.dirs.len-max(0,last)); }
    e.config_changed = true;
    e.cwd.clear();
    let _ = unix::cwd(e.cwd);
    var root: u8[>..] = [];
    path::workspace(e.cwd,root);
    if e.root != root {
        e.root.clear();
        e.root.append(root);
        e.root_changed = true;
        e.local_trust = false;
        e.server_trust = false;
    }
    message(e,e.cwd);
}

fn find_buffer(e: const Editor&, name: const u8[:]) -> i64 {
    for doc,i in e.docs {
        if !doc.active || doc.path.len == 0 { continue; }
        if doc.path == name || path::relative(doc.path,e.cwd) == name { return i; }
    }
    return -1;
}

fn close_buffers(e: Editor&, cmd: const u8[:], args: const reg::Values&, force: bool, skip_visible: bool) {
    // Finish path assignments before resolving explicit names. A close
    // by ID can discard its own in-flight :format without waiting for it.
    if args.items.len > 0 && !wait_for_saves(e) && !force { return; }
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
    var modified: i64[>..] = [];
    for id in targets { if !close_buffer(e,id,force) { modified.push(id); } }
    report_unsaved(e,modified,cmd);
}

fn read_into_selection(e: Editor&, file: const u8[:]) {
    var name: u8[>..] = [];
    if !path::canonicalize(file,name) { fail(e,"Invalid path"); return; }
    if !wait_for_saves(e,-1,name) { return; }
    var text: u8[>..] = [];
    var enc: u8[>..] = [];
    var bom = false;
    let doc = e.docs[e.doc];
    if !read_document(e,name,path::metadata(name),doc.encoding,text,enc,bom) { return; }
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
        var code = 1;
        if cmd == "cquit" && arg.len > 0 {
            let n,ok = parse_int(arg);
            if !ok || n < 0 || n > 255 { fail(e,"Invalid exit code"); return true; }
            code = n;
        }
        close(e,cmd != "quit",force,cmd);
        if e.quit && cmd == "cquit" { e.exit_code = code as i32; }
    } else if cmd == "write" || cmd == "write-quit" || cmd == "write-buffer-close" ||
              cmd == "exit" || cmd == "update" {
        let needed = (cmd != "exit" && cmd != "update") || dirty(e) || arg.len > 0;
        let background = cmd == "write" || cmd == "update";
        if needed && !save(e,arg,force,format_on_save,code_actions,background) { return true; }
        if cmd == "write-quit" || cmd == "exit" { close(e,false,force,cmd); }
        if cmd == "write-buffer-close" { let _ = close_buffer(e,e.doc,force); }
    } else if cmd == "write-all" || cmd == "write-quit-all" {
        if save_all(e,force,format_on_save,true,code_actions,cmd == "write-all") && cmd == "write-quit-all" { close(e,true,force,cmd); }
    } else if cmd == "new" || cmd == "hsplit-new" || cmd == "vsplit-new" {
        let split = if cmd == "new" { 0 } else if cmd[0] == 'h' { 2 } else { 1 };
        switch(e,new_scratch(e),split);
    } else if cmd == "open" || cmd == "vsplit" || cmd == "hsplit" {
        let split = if cmd == "open" { 0 } else if cmd[0] == 'h' { 2 } else { 1 };
        if args.items.len == 0 { switch(e,e.doc,split); }
        for _,i in args.items {
            let file,pos = cli::parse_file(reg::get(args,i));
            var path_name: u8[>..] = [];
            if !path::canonicalize(file,path_name) { fail(e,"Invalid path"); break; }
            if is_dir(path_name) {
                // In Helix directory callbacks are pushed on the compositor
                // after the other files have opened. Retain the split action.
                e.pending_directories.push(0);
                e.pending_directories.append(path_name);
                e.directory_split = split;
                continue;
            }
            let id = load_document(e,path_name);
            if id < 0 { break; }
            switch(e,id,split);
            select(e,hx::point(hx::pos_at_coords(e.text,pos,true,e.docs[id].revision)));
            let _ = scroll(e,"align_view_center");
        }
    } else if cmd == "buffer-next" || cmd == "buffer-previous" {
        cycle_buffer(e,if cmd == "buffer-next" { 1 } else { -1 });
    } else if cmd == "buffer-close" || cmd == "buffer-close-others" || cmd == "buffer-close-all" {
        close_buffers(e,cmd,args,force,skip_visible);
    } else if cmd == "tutor" { switch(e,new_buffer(e,"",TUTOR)); }
    else if cmd == "move" { let _ = move_file(e,arg,force); }
    else if cmd == "read" { read_into_selection(e,arg); }
    else if cmd == "reload" { let _ = reload(e); }
    else if cmd == "reload-all" {
        let current = e.doc;
        for i in e.docs.len {
            if !e.docs[i].active || e.docs[i].path.len == 0 { continue; }
            if e.doc != i { switch(e,i,0,false); }
            if !reload(e) { break; }
        }
        if e.doc != current { switch(e,current,0,false); }
    } else if cmd == "encoding" {
        if !set_encoding(e,arg,args.items.len > 0) { command_error(e,cmd,"unknown encoding"); }
    } else if cmd == "show-directory" { message(e,e.cwd); }
    else if cmd == "show-directory-stack" {
        message(e,e.cwd);
        for dir in split(e.dirs,0) { if dir.len > 0 { format(e.status," ",dir); } }
    } else if cmd == "change-current-directory" || cmd == "push-directory" || cmd == "pop-directory" {
        change_directory(e,cmd,arg);
    } else if cmd == "config-open" || cmd == "log-open" || cmd == "config-open-workspace" {
        var file: u8[>..] = [];
        if cmd == "config-open-workspace" { path::join(e.root,".helix/config.toml",file); }
        else { file.append(if cmd == "config-open" { e.config.config_file[..] } else { e.config.log_file[..] }); }
        let _ = open_path(e,file,hx::Position {});
    } else { return false; }
    return true;
}
