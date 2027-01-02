// helix-view/src/handlers/lsp.rs::apply_workspace_edit and the file
// operations in helix-view/src/editor.rs. Changes run one at a time: each
// sees the disk and the documents as the previous one left them, and a
// failure keeps everything before it ("abort" in the LSP specification).
namespace editor;

import core.transaction;
import platform.linux;
import stdx.fs;
import stdx.path;
import stdx.remove;
import view.document;
import view.editor;
import view.files;
import view.sync;
import view.writes;
import lsp.blocking;
import lsp.connections;
import lsp.edits;
import lsp.file_requests;
import lsp.result;

struct PendingOperation {
    op: svc::FileOperation = svc::FileOperation.Create,
    target: i64 = 0, origin: i64 = 0, directory: bool = false,
    overwrite: bool = false, ignore: bool = false, server: i64 = 0,
}

// A server asked about a file operation can answer with an edit that needs
// further operations. Each frame is one edit. Its index is the change in
// progress, and "waiting" marks an operation that servers are asked about.
// The bytes hold the edit up to "end", then that operation's two paths.
struct EditFrame {
    provider: i64, start: i64, end: i64, index: i64 = 0,
    waiting: bool = false, pending: PendingOperation = PendingOperation {}, servers: i64,
}

root struct EditStack { frames: EditFrame[>..] = [], bytes: u8[>..] = [], servers: i64[>..] = [] }
var edit_stack = EditStack {};

// The fork recurses until its stack overflows when a server answers every
// operation with another one.
let NESTED_EDITS: i64 = 32;

fn push_edit(provider: i64, edit: const u8[:]) {
    let start = edit_stack.bytes.len;
    edit_stack.bytes.append(edit);
    edit_stack.frames.push(EditFrame { provider:provider, start:start, end:edit_stack.bytes.len,
                                       servers:edit_stack.servers.len, .. });
}

fn pop_edit() {
    let frame = edit_stack.frames.pop();
    edit_stack.bytes.pop_n(edit_stack.bytes.len-frame.start);
    edit_stack.servers.pop_n(edit_stack.servers.len-frame.servers);
}

fn service_workspace_edit(e: Editor&) -> bool {
    var edit: u8[>..] = [];
    let renaming = svc::result.renaming;
    let provider = svc::take_workspace_edit(edit);
    let _ = collect_writes(e, true);
    push_edit(provider, edit);
    var error: u8[>..] = [];
    let failed = run_edits(e, error);
    // The reply to the server follows the changes that it describes.
    sync_services(e);
    svc::flush_changes();
    if failed < 0 { return true; }
    svc::edit_failed(failed, error);
    if renaming {
        var message: u8[>..] = [];
        format(message, "Rename failed at change ", failed, ": ", error);
        fail(e, message);
    }
    return false;
}

// Return the index of the outermost change that failed, or -1.
fn run_edits(e: Editor&, error: u8[>..]&) -> i64 {
    while edit_stack.frames.len > 0 {
        let top = edit_stack.frames.len-1;
        let ok = if edit_stack.frames[top].waiting { ask_server(e, error) } else { run_changes(e, error) };
        if ok { continue; }
        let failed = edit_stack.frames[top].index;
        pop_edit();
        if top == 0 { return failed; }
        hxlog::record(hxlog::ERROR, "helix_view::editor", "failed to apply workspace edit: ", error);
        error.clear();
    }
    return -1;
}

fn run_changes(e: Editor&, error: u8[>..]&) -> bool {
    let frame .= edit_stack.frames[edit_stack.frames.len-1];
    var edit: u8[>..] = [];
    edit.append(edit_stack.bytes[frame.start..frame.end]);
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(edit, nodes, decoded);
    let documents .= json::member(root, "documentChanges");
    let ordered = rpc::array(documents);
    var change .= rpc::nth(if ordered { documents } else { json::member(root, "changes") }, frame.index);
    while change {
        let resource = ordered && lsp::resource_operation(change);
        let ok = if resource { begin_operation(e, change, error) }
                 else if ordered {
                     let target .= json::member(change, "textDocument");
                     edit_document(e, frame.provider, rpc::string(target, "uri"), json::member(target, "version"),
                                   json::member(change, "edits"), error)
                 } else { edit_document(e, frame.provider, change.key, null, change, error) };
        if !ok || frame.waiting { return ok; }
        frame.index += 1;
        change .= change.next;
    }
    pop_edit();
    return true;
}

fn resource_path(target: const u8[:], out: u8[>..]&, error: u8[>..]&) -> bool {
    if lsp::decode_uri(target, out) { return true; }
    svc::uri_error(target, error);
    return false;
}

fn edit_document(e: Editor&, provider: i64, target: const u8[:], version: json::WireNode?, items: json::WireNode?,
                 error: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    if !resource_path(target, file, error) { return false; }
    let opened = document_id(e, file) < 0;
    let id = load_document(e, file);
    var message: u8[>..] = [];
    if id < 0 {
        format(message, "failed to open document: ", file, ": ", e.status);
        fail(e, message);
        error.append("file not found");
        return false;
    }
    if rpc::nonnull(version) {
        // No server has seen a document that this edit opens. Its version is
        // the initial one.
        sync_services(e);
        if rpc::number(version) != (if opened { 0 } else { svc::document_version(file) }) {
            message.append("outdated workspace edit for ");
            debug::quoted(message, file);
            fail(e, message);
            error.append("document has changed");
            return false;
        }
    }
    var edits: lsp::TextEdit[>..] = [];
    let _ = lsp::read_edits(items, edits);
    var visit = begin_visit(e);
    if id != e.doc { visit_document(e, visit, id); }
    let ok = apply_text_edits(e, svc::provider_encoding(provider), edits);
    if id != visit.current { finish_visit(e, visit); e.hidden_changed = true; }
    if !ok { error.append(e.status); }
    return ok;
}

fn apply_text_edits(e: Editor&, encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:]) -> bool {
    var starts: i64[>..] = [];
    var changes: diff::Change[>..] = [];
    var text: u8[>..] = [];
    lsp::index_document(active_text(e), starts);
    lsp::generate_transaction_from_edits(lsp::Document { text:active_text(e), starts:starts, encoding:encoding },
                                         edits, changes, text);
    if changes.len == 0 { return true; }
    var t = hx::Transaction {};
    for c in changes { hx::change(t, c.start, c.end, text[c.a..c.b]); }
    if !apply(e, t) { return false; }
    checkpoint(e);
    return true;
}

fn begin_operation(e: Editor&, change: json::WireNode?, error: u8[>..]&) -> bool {
    let kind = rpc::string(change, "kind");
    let options .= json::member(change, "options");
    var target: u8[>..] = [];
    var origin: u8[>..] = [];
    var next = PendingOperation { overwrite:rpc::boolean(options, "overwrite"), .. };
    if kind == "rename" {
        next.op = svc::FileOperation.Rename;
        if !resource_path(rpc::string(change, "oldUri"), origin, error) ||
           !resource_path(rpc::string(change, "newUri"), target, error) { return false; }
    } else if !resource_path(rpc::string(change, "uri"), target, error) { return false; }
    if kind == "delete" {
        next.op = svc::FileOperation.Delete;
        next.overwrite = rpc::boolean(options, "recursive");
        if rpc::boolean(options, "ignoreIfNotExists") && !path::metadata(target).exists { return true; }
    } else {
        next.ignore = !next.overwrite && rpc::boolean(options, "ignoreIfExists");
        let answer = existing_target(next, target, error);
        if answer >= 0 { return answer == 1; }
    }
    if origin == target { return true; }
    return start_operation(e, next, target, origin, error);
}

// Ask the interested servers first. Without any, act at once.
fn start_operation(e: Editor&, operation: PendingOperation, target: const u8[:], origin: const u8[:],
                   error: u8[>..]&) -> bool {
    var next = operation;
    next.directory = path::directory(if next.op == svc::FileOperation.Rename { origin } else { target });
    let first = edit_stack.servers.len;
    if e.service_active { svc::interested_servers(next.op, target, origin, next.directory, edit_stack.servers); }
    if edit_stack.servers.len == first { return perform(e, next, target, origin, error); }
    if edit_stack.frames.len > NESTED_EDITS { error.append("too many nested file operations"); return false; }
    let frame .= edit_stack.frames[edit_stack.frames.len-1];
    next.target = edit_stack.bytes.len;
    edit_stack.bytes.append(target);
    next.origin = edit_stack.bytes.len;
    edit_stack.bytes.append(origin);
    next.server = first;
    frame.pending = next;
    frame.waiting = true;
    return true;
}

// Synchronize every document first. The servers compute their edits from
// the text that earlier changes in the same request produced.
fn ask_server(e: Editor&, error: u8[>..]&) -> bool {
    let frame .= edit_stack.frames[edit_stack.frames.len-1];
    let next = frame.pending;
    var target: u8[>..] = [];
    var origin: u8[>..] = [];
    target.append(edit_stack.bytes[next.target..next.origin]);
    origin.append(edit_stack.bytes[next.origin..]);
    sync_services(e);
    svc::flush_changes();
    if next.server < edit_stack.servers.len {
        frame.pending.server += 1;
        let id = edit_stack.servers[next.server];
        var edit: u8[>..] = [];
        svc::will_operation(id, next.op, target, origin, next.directory, edit);
        if edit.len > 0 { push_edit(id, edit); }
        return true;
    }
    if !perform(e, next, target, origin, error) { return false; }
    edit_stack.bytes.pop_n(edit_stack.bytes.len-frame.end);
    edit_stack.servers.pop_n(edit_stack.servers.len-frame.servers);
    frame.waiting = false;
    frame.index += 1;
    // The :move command has an operation but no surrounding edit.
    if frame.start == frame.end { pop_edit(); }
    return true;
}

fn perform(e: Editor&, next: PendingOperation, target: const u8[:], origin: const u8[:], error: u8[>..]&) -> bool {
    if next.op == svc::FileOperation.Create { return create_file(e, next, target, error); }
    if next.op == svc::FileOperation.Delete { return delete_path(e, next, target, error); }
    return move_path(e, next, origin, target, error);
}

fn failed_status(error: u8[>..]&, status: i64) -> bool {
    path::os_error(error, status);
    return false;
}

// An existing target ends an operation without "overwrite". The answer is
// the operation's result, or -1 when it can proceed.
fn existing_target(next: PendingOperation, file: const u8[:], error: u8[>..]&) -> i64 {
    if next.overwrite { return -1; }
    let _, status = path::metadata_result(file, false);
    if status == -2 { return -1; }
    if status < 0 { path::os_error(error, status); return 0; }
    if next.ignore { return 1; }
    format(error, if next.op == svc::FileOperation.Create { "cannot create existing file " }
                 else { "cannot rename to existing file " }, file);
    return 0;
}

fn create_file(e: Editor&, next: PendingOperation, file: const u8[:], error: u8[>..]&) -> bool {
    let parent = path::mkdir_all_result(path::parent(file));
    if parent < 0 { return failed_status(error, parent); }
    let existed = next.overwrite && path::metadata(file).exists;
    let status = disk::create_empty(file, next.overwrite);
    // Another process created the file after the check for it.
    if status == -17 && next.ignore { return true; }
    if status < 0 { return failed_status(error, status); }
    if e.service_active { svc::did_create(file, false, existed); }
    return true;
}

fn delete_path(e: Editor&, next: PendingOperation, file: const u8[:], error: u8[>..]&) -> bool {
    let status = if next.directory { disk::remove_directory(file, next.overwrite) } else { unix::hx_unlink(file) };
    if status < 0 { return failed_status(error, status); }
    // Open buffers survive. A later write recreates their files.
    for &doc in e.docs {
        if doc.active && path::in_tree(doc.path, file, next.directory) { doc.last_disk = path::Metadata {}; }
    }
    if e.service_active { svc::did_delete(file, next.directory); }
    return true;
}

fn move_path(e: Editor&, next: PendingOperation, old: const u8[:], new: const u8[:], error: u8[>..]&) -> bool {
    // Two buffers cannot share a path. The fork creates such a pair here
    // and reports both under one URI.
    var name: u8[>..] = [];
    for doc in e.docs {
        if !doc.active || !path::in_tree(doc.path, old, next.directory) { continue; }
        name.clear();
        format(name, new, doc.path[old.len..]);
        if name.len >= 4096 || document_id(e, name) >= 0 {
            error.append("destination invalid or already open");
            return false;
        }
    }
    let on_disk = path::metadata(old, false).exists;
    if on_disk {
        let status = if next.overwrite { unix::hx_replace(old, new) } else { unix::hx_rename_new(old, new) };
        if status == -17 && next.ignore { return true; }
        if status < 0 { return failed_status(error, status); }
        hxlog::record(hxlog::INFO, "helix_view::editor", "Moved file to ", new);
    }
    // Documents keep their identity, text, history and selections.
    for i in e.docs.len {
        if !e.docs[i].active || !path::in_tree(e.docs[i].path, old, next.directory) { continue; }
        name.clear();
        format(name, new, e.docs[i].path[old.len..]);
        unregister_file(e, i);
        assign_path(e, i, name);
    }
    if !e.service_active { return true; }
    sync_services(e);
    svc::did_move(old, new, path::directory(new), on_disk);
    return true;
}

// helix-term/src/commands/typed.rs::move_buffer_impl.
fn move_document(e: Editor&, old: const u8[:], new: const u8[:], error: u8[>..]&) -> bool {
    push_edit(0, "");
    let ok = start_operation(e, PendingOperation { op:svc::FileOperation.Rename, overwrite:true, .. }, new, old, error);
    if !ok || !edit_stack.frames[0].waiting { pop_edit(); return ok; }
    return run_edits(e, error) < 0;
}
