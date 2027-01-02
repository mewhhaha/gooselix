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
import stdx.bundle;
import term.commands.windows;
import term.commands.options;
import term.commands.movement;

// Both --tutor and :tutor open the first runtime copy like an ordinary
// document. Preserve its encoding, language, selection and any unsaved
// changes, then detach its path so a simple :write cannot modify it.
fn open_tutor(e: Editor&, reason: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    if !runtime::locate("tutor", file) {
        var text: u8[>..] = [];
        let _ = bundle::read("runtime/tutor", text);
        let id = new_buffer(e, "", text);
        if id < 0 { return false; }
        switch(e, id);
        return true;
    }
    if !open_path(e, file, tui::Split.Replace, reason) { return false; }
    if e.service_active { svc::closed(file); }
    let workspace = remember_workspace(e, "");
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
fn push_directory(e: Editor&) {
    if e.dirs.len == 10 { remove_at(e.dirs, 0); }
    let entry .= e.dirs.push(Directory {});
    entry.name.append(e.cwd);
}

fn pop_directory(e: Editor&) {
    if e.dirs.len == 0 { fail(e, "Stack is empty"); return; }
    let previous = e.dirs.pop();
    enter_directory(e, "pop-directory", previous.name);
}

fn change_directory(e: Editor&, cmd: const u8[:], dest: const u8[:]) {
    var supplied: u8[>..] = [];
    if dest == "-" {
        if e.last_cwd.len == 0 { command_error(e, cmd, "No previous working directory"); return; }
        supplied.append(e.last_cwd);
    } else { path::expand_tilde(dest, supplied); }
    enter_directory(e, cmd, supplied);
}

fn enter_directory(e: Editor&, cmd: const u8[:], supplied: const u8[:]) {
    var name: u8[>..] = [];
    var message: u8[>..] = [];
    if supplied.len == 0 { name.append(e.cwd); }
    else if !path::canonicalize(supplied, name) {
        if !contains(supplied, 0) { command_error(e, cmd, "Invalid directory"); return; }
        format(message, "Could not change working directory to '", supplied, "': ", path::UNEXPECTED_NUL);
        command_error(e, cmd, message);
        return;
    }
    let rc = path::set_working_dir(name);
    if rc < 0 {
        format(message, "Could not change working directory to '", supplied, "': ");
        path::os_error(message, rc);
        command_error(e, cmd, message);
        return;
    }
    e.config_changed = true;
    e.last_cwd.clear();
    e.last_cwd.append(e.cwd);
    e.cwd.clear();
    e.cwd.append(name);
    var root: u8[>..] = [];
    path::workspace(e.cwd, root);
    if e.root != root {
        e.root.clear();
        e.root.append(root);
        e.root_changed = true;
        e.local_trust = false;
        e.server_trust = false;
    }
    clear_status(e);
    format(e.status, "Current working directory is now ", e.cwd);
}

fn show_directory(e: Editor&) {
    var msg: u8[>..] = [];
    format(msg, "Current working directory is ", e.cwd);
    if path::metadata(e.cwd).exists { message(e, msg); }
    else { msg.append(" (deleted)"); fail(e, msg); }
}

fn show_directories(e: Editor&) {
    if e.dirs.len == 0 { fail(e, "Stack is empty"); return; }
    clear_status(e);
    for back in e.dirs.len {
        if back > 0 { e.status.push(' '); }
        e.status.append(e.dirs[e.dirs.len-1-back].name);
    }
}

fn find_buffer(e: const Editor&, name: const u8[:]) -> i64 {
    for doc, i in e.docs {
        if !doc.active || doc.path.len == 0 { continue; }
        var short: u8[>..] = [];
        if path::same_components(doc.path, name) || path::same_components(path::display(doc.path, e.cwd, short), name) { return i; }
    }
    return -1;
}

fn named_buffers(e: Editor&, args: const reg::Values&, out: i64[>..]&) {
    if args.items.len == 0 { out.push(e.doc); return; }
    var missing: u8[>..] = [];
    for _, i in args.items {
        let name = reg::get(args, i);
        let id = find_buffer(e, name);
        if id >= 0 { out.push(id); continue; }
        format(missing, if missing.len == 0 { "cannot close non-existent buffers: " } else { ", " }, "'", name, "'");
    }
    if missing.len > 0 { fail(e, missing); }
}

fn is_shown(e: const Editor&, id: i64) -> bool {
    for node in e.tree.nodes { if node.view && node.doc == id { return true; } }
    false
}

fn close_buffers(e: Editor&, name: const u8[:], args: const reg::Values&, which: keys::Buffers, force: bool,
                 skip_visible: bool) {
    var targets: i64[>..] = [];
    if which == keys::Buffers.Named { named_buffers(e, args, targets); }
    else {
        for doc, i in e.docs {
            if !doc.active || (which == keys::Buffers.Others && i == e.doc) { continue; }
            if !skip_visible || !is_shown(e, i) { targets.push(i); }
        }
    }
    for id in targets { if !flush_saves(e, name, id) { return; } }
    var modified: i64[>..] = [];
    for id in targets { if !close_buffer(e, id, force) { modified.push(id); } }
    report_unsaved(e, modified, name);
}

fn read_into_selection(e: Editor&, file: const u8[:]) {
    var name: u8[>..] = [];
    let valid = path::canonicalize(file, name);
    if valid && !wait_for_saves(e, -1, name) { return; }
    var text: u8[>..] = [];
    var enc: u8[>..] = [];
    var bom = false;
    let doc = e.docs[e.doc];
    let meta = path::metadata(name);
    if !valid || !path::regular(meta) {
        var path_arg: u8[>..] = [];
        path::expand_tilde(file, path_arg);
        var err: u8[>..] = [];
        err.append("path is not a file: ");
        debug::quoted(err, path_arg);
        command_error(e, "read", err);
        return;
    }
    if !read_document(e, name, meta, doc.encoding, text, enc, bom) {
        var err: u8[>..] = [];
        format(err, "error ", if unix::hx_access(name, 4) < 0 { "opening" } else { "reading" }, " file: ", e.status);
        command_error(e, "read", err);
        return;
    }
    var t = hx::Transaction {};
    for r in e.ranges {
        let p = r.head;
        hx::change(t, p, p, text);
    }
    let _ = apply(e, t);
}

// Rust parses i32 with a fallback of one. It applies before the check for
// unsaved buffers, so a later quit retains it.
fn set_exit_code(e: Editor&, arg: const u8[:]) {
    let n, ok = parse_int(arg);
    e.exit_code = if ok && n >= -2147483648 && n <= 2147483647 { n as i32 } else { 1 };
}

// Returns true if a command that saves may go on. Those that wait for the
// write report failures through the prompt. Standalone :write errors
// arrive asynchronously.
fn write(e: Editor&, name: const u8[:], args: const reg::Values&, force: bool, flags: i64, background: bool) -> bool {
    let formats = flags&keys::NO_FORMAT == 0;
    let supplied = args.items.len > 0;
    if save(e, reg::get(args, 0), force, formats, flags&keys::NO_CODE_ACTIONS == 0, background, name, supplied) {
        if !background { clear_status(e); }
        return true;
    }
    if background { return false; }
    let untitled = !supplied && e.docs[e.doc].path.len == 0;
    if !untitled && e.error {
        var msg: u8[>..] = [];
        format(msg, "'", name, "': ", e.status);
        e.status.clear();
        e.status.append(msg);
    }
    // The job that formats and saves only shows that there is no path.
    untitled && formats && e.config.auto_format
}

// write_buffer_close resolves its target using the paths at submission. The
// new name only takes effect when the save finishes.
fn write_and_close(e: Editor&, name: const u8[:], args: const reg::Values&, force: bool, flags: i64) {
    let arg = reg::get(args, 0);
    let target = if arg.len > 0 { find_buffer(e, arg) } else { e.doc };
    if !write(e, name, args, force, flags, false) { return; }
    if target < 0 {
        var msg: u8[>..] = [];
        format(msg, "cannot close non-existent buffers: '", arg, "'");
        fail(e, msg);
    } else if !close_buffer(e, target, false) { report_unsaved(e, [target], name); }
}

fn write_all(e: Editor&, force: bool, flags: i64, background: bool) -> bool {
    save_all(e, force, flags&keys::NO_FORMAT == 0, true, flags&keys::NO_CODE_ACTIONS == 0, background)
}

fn open_files(e: Editor&, cmd: const u8[:], args: const reg::Values&, split: tui::Split) {
    for _, i in args.items {
        let file, pos = cli::parse_file(reg::get(args, i));
        var path_name: u8[>..] = [];
        if !path::canonicalize(file, path_name) {
            command_error(e, cmd, if contains(file, 0) { path::UNEXPECTED_NUL } else { IRREGULAR_FILE });
            break;
        }
        if path::directory(path_name) {
            // In Helix directory callbacks are pushed on the compositor
            // after the other files have opened. Retain the split action.
            var directory: u8[>..] = [];
            path::expand_tilde(file, directory);
            queue_directory(e, directory, split, false);
            continue;
        }
        if !resolve_pending_path(e, path_name) { break; }
        let id = load_document(e, path_name);
        if id < 0 { explain(e, cmd); break; }
        switch(e, id, split);
        select(e, hx::point(hx::pos_at_coords(active_text(e), pos, true, e.docs[id].revision)));
        center_jump(e);
    }
}

fn open_named(e: Editor&, cmd: const u8[:], file: const u8[:]) {
    var reason: u8[>..] = [];
    if !open_path(e, file, tui::Split.Replace, reason) && reason.len > 0 { command_error(e, cmd, reason); }
}

// Each view of a reloaded buffer then follows its cursor.
fn reload_all(e: Editor&) {
    var loaded: bool[>..] = [];
    var visit = begin_visit(e);
    for i in e.docs.len {
        loaded.push(e.docs[i].path.len == 0);
        if !e.docs[i].active || loaded[i] { continue; }
        visit_document(e, visit, i);
        if wait_for_saves(e, i) { loaded[i] = reload(e); }
    }
    finish_visit(e, visit);
    for &node, id in e.tree.nodes {
        if tui::is_view(e.tree, id) && loaded[node.doc] { node.vp.refresh = tui::ViewRefresh.Ensure; }
    }
}
