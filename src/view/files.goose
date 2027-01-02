// helix-view/src/document.rs and editor.rs -- the file-backed document
// lifecycle. Only the focused document owns the editable array.
namespace editor;
import term.logging;
import os;
import stdx.debug;
import view.graphics;
import view.tree;
import core.chars;
import core.diff;
import core.editor_config;
import loader.editorconfig;
import core.history;
import core.line_ending;
import core.position;
import core.selection;
import core.syntax;
import core.syntax.config;
import core.transaction;
import platform.process;
import platform.linux;
import stdx.path;
import stdx.fs;
import view.document;
import view.editor;
import view.encoding;
import view.transcode;
import view.sync;
import view.writes;
import view.formatter;
import lsp.save;
import lsp.services;
import lsp.state;
import lsp.result;
import lsp.edits;
import view.workspace_edit;
import stdx.bytes;

let IRREGULAR_FILE = "path must be a regular file, symlink, or directory";

// On failure the status is the text of Helix's DocumentOpenError. Commands
// add their own context to it. TEXT can be the bytes of a slot.
fn read_document(e: Editor&, name: const u8[:], meta: path::Metadata, preferred: const u8[:],
                 text: u8[>..]&, label: u8[>..]&, bom: bool&, slot: i64 = -1) -> bool {
    if !path::regular(meta) { fail(e, IRREGULAR_FILE); return false; }
    if meta.size < 0 || meta.size > unix::document_limit() {
        fail(e, "File exceeds the document size limit for this build");
        return false;
    }
    let active = slot == hx::live_slot;
    var start = if slot >= 0 { hx::head_room(meta.size, unix::document_limit()) } else { 0 };
    var valid = 0;
    let status = disk::read_prefixed(name, meta, text, start) { part =>
        valid += hx::valid_bytes(part[valid..]);
        if active { hx::index_start(part); }
    };
    let checked = status == 0 && valid == text.len-start;
    if active && !checked { hx::invalidate_lines(); }
    if status < 0 {
        var reason: u8[>..] = [];
        path::os_error(reason, status);
        fail(e, reason);
        return false;
    }
    let decoded = if slot >= 0 { encoding::decode_window(text, preferred, label, bom, start, checked) }
                  else { encoding::decode_in_place(text, preferred, label, bom, checked) };
    if active && (bom || !encoding::utf8(label)) { hx::invalidate_lines(); }
    if !decoded {
        fail(e, if text.len > unix::document_limit() { "Decoded text exceeds the document size limit for this build" }
               else { "Could not decode file with the requested encoding" });
        return false;
    }
    if slot >= 0 { hx::adopt_bytes(hx::slot(slot), start, unix::document_limit()); }
    true
}

fn load_document(e: Editor&, file: const u8[:]) -> i64 {
    var name: u8[>..] = [];
    if !path::canonicalize(file, name) { fail(e, "Invalid path"); return -1; }
    if !collect_writes(e, true, -1, name) { return -1; }
    let existing = document_id(e, name);
    if existing >= 0 { mark_focused(e, existing); return existing; }
    let meta = path::metadata(name);
    var text: u8[>..] = [];
    var label: u8[>..] = [];
    var bom = false;
    let settings = if e.config.editor_config { ec::lookup(name) } else { ec::Settings {} };
    let preferred = ec::charset(settings);
    // Read the first file and large ones directly into the place where they
    // are active later.
    let slot = if !meta.exists { -1 } else if e.docs.len == 0 && e.doc < 0 { hx::live_slot }
               else if meta.size >= hx::LARGE_TEXT { hx::free_slot() } else { -1 };
    if slot >= 0 {
        svc::keep_shared(slot);
        if !read_document(e, name, meta, preferred, hx::slot(slot).bytes, label, bom, slot) { return -1; }
    } else if meta.exists {
        if !read_document(e, name, meta, preferred, text, label, bom) { return -1; }
    } else {
        let ending = settings.line_ending;
        let crlf = if ending >= 0 { ending == 1 } else { e.config.line_ending == LineEnding.Crlf };
        text.append(if crlf { "\r\n" } else { "\n" });
    }
    let id = new_buffer(e, name, if slot >= 0 { hx::whole_text(hx::slot(slot)) } else { text[..] }, slot, settings);
    if id < 0 { return -1; }
    hxlog::record(hxlog::INFO, "helix_view::document", if meta.exists { "Opened " } else { "New file " }, name);
    let doc .= e.docs[id];
    if meta.exists { doc.last_disk = meta; }
    doc.readonly = disk::readonly(name);
    // An explicit charset determines the output encoding and clears
    // the output BOM flag. The decoder still honors a BOM on input.
    doc.bom = bom && preferred.len == 0;
    if preferred.len > 0 { doc.encoding.clear(); doc.encoding.append(preferred); }
    else if label.len > 0 { doc.encoding.clear(); doc.encoding.append(label); }
    id
}

// The caller explains why a file did not open. An empty reason means that
// an earlier save failed, which the status already reports.
fn open_path(e: Editor&, file: const u8[:], split: tui::Split, reason: u8[>..]&) -> bool {
    if !resolve_pending_path(e, file) { return false; }
    if open_resolved(e, file, hx::Position {}, split) { return true; }
    reason.append(e.status);
    false
}

// A server callback already owns the result slot used for save actions.
// Only user opens can drive another service request to completion.
fn open_resolved(e: Editor&, file: const u8[:], pos: hx::Position, split: tui::Split) -> bool {
    let id = load_document(e, file);
    if id < 0 { return false; }
    switch(e, id, split);
    if pos.row > 0 || pos.col > 0 {
        select(e, hx::point(hx::pos_at_coords(active_text(e), pos, true)));
    }
    true
}

fn replace_document(e: Editor&, text: const u8[:]) -> bool {
    if bytes::same(active_text(e), text) { return true; }
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(active_text(e), text, changes);
    var t = hx::Transaction {};
    for c in changes { hx::change(t, c.start, c.end, text[c.a..c.b]); }
    apply(e, t)
}

// helix-view/src/editor.rs::get_synced_view_id. Use a selection that
// already belongs to this document when reloading or writing all buffers.
// Creating temporary selections in the focused pane makes its first
// real visit inherit the cursor movement of a background edit.
struct BufferVisit {
    current: i64,
    focus: i64,
    mode: Mode,
    restore_cursor: bool,
    follow: bool,
    displaced: i64 = -1,
    vp: tui::Viewport = tui::Viewport {},
}

fn begin_visit(e: const Editor&) -> BufferVisit {
    BufferVisit { current: e.doc, focus: e.tree.focus, mode: e.mode,
                  restore_cursor: e.restore_cursor, follow: e.follow, .. }
}

fn visit_document(e: Editor&, visit: BufferVisit&, id: i64) {
    var view = visit.focus;
    if id != visit.current && state_index(e, view, id) < 0 {
        for s in e.views {
            if s.doc == id && tui::is_view(e.tree, s.view) { view = s.view; break; }
        }
    }
    if e.doc == id && e.tree.focus == view { return; }
    save_view(e);
    if visit.displaced >= 0 {
        let node .= e.tree.nodes[e.tree.focus];
        node.doc = visit.displaced;
        node.vp = visit.vp;
    }
    let previous = e.tree.nodes[view].doc;
    visit.displaced = if previous != id { previous } else { -1 };
    visit.vp = e.tree.nodes[view].vp;
    activate(e, view, id);
    e.mode = Mode.Normal;
}

fn finish_visit(e: Editor&, visit: BufferVisit&) {
    visit_document(e, visit, visit.current);
    e.mode = visit.mode;
    e.restore_cursor = visit.restore_cursor;
    e.follow = visit.follow;
}

fn reload(e: Editor&) -> bool {
    let doc = e.docs[e.doc];
    if doc.path.len == 0 { return true; }
    let meta = path::metadata(doc.path);
    if !meta.exists {
        var short: u8[>..] = [];
        var msg: u8[>..] = [];
        msg.append("can't find file to reload from ");
        debug::quoted(msg, path::display(doc.path, e.cwd, short));
        fail(e, msg);
        return false;
    }
    e.docs[e.doc].readonly = disk::readonly(doc.path);
    // Only opening checks for a regular file, so a read reports a directory.
    if path::directory(meta) { fail(e, disk::DIRECTORY); return false; }
    var text: u8[>..] = [];
    var name: u8[>..] = [];
    var bom = false;
    if !read_document(e, doc.path, meta, doc.encoding, text, name, bom) { return false; }
    checkpoint(e);
    if !replace_document(e, text) { return false; }
    checkpoint(e);
    let updated .= e.docs[e.doc];
    updated.last_disk = meta;
    updated.branch.saved = updated.branch.current;
    // A BOM can select the decoder for this read. As in reload_text,
    // retain the document's chosen output encoding and original BOM flag.
    detect_indent_and_line_ending(updated, active_text(e));
    if e.service_active { svc::reload_git(updated.path, updated.encoding); }
    refresh_pairs(e);
    true
}

fn set_encoding(e: Editor&, label: const u8[:], specified: bool) -> bool {
    if !specified {
        let enc = e.docs[e.doc].encoding;
        if encoding::utf8(enc) { message(e, "UTF-8"); }
        else if starts_with(enc, "utf-") {
            var name: u8[>..] = [];
            for c in enc { name.push(if c >= 'a' && c <= 'z' { c-32 } else { c }); }
            message(e, name);
        } else { message(e, enc); }
        return true;
    }
    let canonical = encoding::for_label(label);
    if canonical.len == 0 { return false; }
    let doc .= e.docs[e.doc];
    doc.encoding.clear();
    doc.encoding.append(canonical);
    e.synced_revision = -1;
    true
}

// Use ordinary transactions so save-time normalization is undoable, and
// every selection (including those in other views) stays on a valid gap.
fn normalize_write(e: Editor&) {
    let doc = e.docs[e.doc];
    let settings = doc.editor_config;
    if settings.trim_trailing == 1 || (settings.trim_trailing < 0 && e.config.trim_trailing) {
        var t = hx::Transaction {};
        let text = active_text(e);
        var p = 0;
        while p < text.len {
            let end = hx::line_end(text, p);
            var q = end;
            while q > p && hx::char_is_whitespace(hx::char_before(text, q)) { q = hx::prev_char(text, q); }
            hx::delete(t, q, end);
            p = hx::next_line(text, end);
        }
        let _ = apply(e, t);
    }
    if e.config.trim_final {
        var p = active_text(e).len;
        var end = p;
        while p > 0 {
            let prev = hx::end_without_line_ending(active_text(e)[..p]);
            if prev == p { break; }
            end = p;
            p = prev;
        }
        if end < active_text(e).len {
            var t = hx::Transaction {};
            hx::delete(t, end, active_text(e).len);
            let _ = apply(e, t);
        }
    }
    let insert_final = settings.insert_final_newline == 1 ||
                       (settings.insert_final_newline < 0 && e.config.insert_final_newline);
    let size = active_text(e).len;
    if insert_final && size > 0 && hx::get_line_ending(active_text(e)).len == 0 {
        var t = hx::Transaction {};
        hx::change(t, size, size, eol(doc));
        let _ = apply(e, t);
    }
}

// Apply completions and formatting. Validate a hidden document's base
// text before changing it. Its edits stay undoable and unsaved, just as
// if the user had typed them.
fn service_edits(e: Editor&) -> bool {
    if svc::result.workspace.len > 0 { return service_workspace_edit(e); }
    if !collect_writes(e, true) { return false; }
    if svc::result.file.len > 0 { return hidden_edits(e); }
    var t = hx::Transaction {};
    for edit in svc::result.edits {
        hx::change(t, edit.start, edit.end, svc::result.data[edit.a..edit.b]);
    }
    if !hx::prepare(t, active_text(e).len) { fail(e, "Workspace edit cancelled: invalid changes"); return false; }
    if t.edits.len > 0 && !apply(e, t) { return false; }
    if svc::result.selections.len > 0 {
        e.ranges.clear();
        e.ranges.append(svc::result.selections);
        e.primary = svc::result.primary;
        normalize(e);
        e.follow = true;
    }
    if e.mode != Mode.Insert { checkpoint(e); }
    true
}

fn hidden_edits(e: Editor&) -> bool {
    let id = document_id(e, svc::result.file);
    if id < 0 || id == e.doc || stored_text(e.docs[id]) != svc::result.original {
        fail(e, "Workspace edit cancelled: a file changed");
        return false;
    }
    var visit = begin_visit(e);
    visit_document(e, visit, id);
    let ok = replace_document(e, svc::result.updated);
    checkpoint(e);
    finish_visit(e, visit);
    e.hidden_changed = true;
    ok
}

// helix-term/src/commands/typed.rs::write_impl and write_all_impl.
// Each action operates on the result of the previous action. Use the
// document ID throughout so focus changes cannot redirect the write.
fn apply_format(e: Editor&, id: i64, manual: bool) -> bool {
    if formatter::current().message.len > 0 {
        if manual { fail(e, formatter::current().message); return false; }
        hxlog::record(hxlog::WARN, "helix_view::document", "Formatter failed: ", formatter::current().message);
        return true;
    }
    // A delayed formatter must never discard intervening input.
    if e.docs[id].revision != formatter::current().revision { return true; }
    let original = e.doc;
    let mode = e.mode;
    let restore = e.restore_cursor;
    let follow = e.follow;
    if original != id { switch(e, id, tui::Split.Replace, false); }
    let ok = replace_document(e, formatter::current().output);
    if ok {
        checkpoint(e);
        detect_indent_and_line_ending(e.docs[id], active_text(e));
    }
    if original != id {
        switch(e, original, tui::Split.Replace, false);
        e.mode = mode;
        e.restore_cursor = restore;
        e.follow = follow;
        e.hidden_changed = true;
    }
    ok
}

fn finish_preparation(e: Editor&, request: SavePreparation) -> bool {
    let id = request.doc;
    if !e.docs[id].active { return true; }
    if request.external && !apply_format(e, id, request.manual) { return false; }
    if request.manual { return true; }
    var name: u8[>..] = [];
    if request.explicit { name.append(request.name); }
    else { name.append(e.docs[id].path); }
    let existing = document_id(e, name);
    if existing >= 0 && existing != id { fail(e, "A buffer for this file is already open"); return false; }
    let _ = collect_writes(e, true, id);
    write_snapshot(e, id, name, request.force, request.background)
}

fn release_preparation(request: SavePreparation) {
    if request.chain >= 0 { svc::select_save(request.chain); svc::release_save(); }
    if request.formatter >= 0 { formatter::select(request.formatter); formatter::release(); }
}

fn remove_preparation(e: Editor&, index: i64) {
    release_preparation(e.preparing[index]);
    for i in index+1..e.preparing.len { e.preparing[i-1] = e.preparing[i]; }
    e.preparing.pop_n(1);
}

enum Progress { Waiting, Ready, Failed }

// Apply the edits of one save as they arrive. It is ready for the formatter
// once the servers have nothing left to answer.
fn advance_server(e: Editor&, wait: bool, changed: bool&) -> Progress {
    while svc::save_step(wait) {
        if !svc::has_workspace_edits() {
            if !wait { return Progress.Waiting; }
            if svc::busy() {
                fail(e, "Could not finish saving while a server response is pending");
                return Progress.Failed;
            }
            continue;
        }
        // A failed code action does not stop the remaining steps.
        let action = svc::result.workspace.len > 0;
        let ok = service_edits(e) || action;
        svc::edits_applied(ok);
        svc::clear_result();
        changed = true;
        if !ok { return Progress.Failed; }
        sync_services(e);
    }
    Progress.Ready
}

fn advance_formatter(e: Editor&, index: i64, wait: bool) -> bool {
    if e.preparing[index].formatter < 0 {
        e.preparing[index].formatter = formatter::take();
        if e.preparing[index].formatter < 0 { return false; }
        formatter::start(e, e.preparing[index].doc);
    }
    formatter::select(e.preparing[index].formatter);
    formatter::poll(wait)
}

fn advance_save(e: Editor&, index: i64, wait: bool, changed: bool&) -> Progress {
    let id = e.preparing[index].doc;
    if !e.docs[id].active { return Progress.Ready; }
    let server = e.preparing[index].format || e.preparing[index].actions;
    if server {
        if e.preparing[index].chain < 0 {
            let doc = e.docs[id];
            e.preparing[index].chain = svc::begin_save(e.preparing[index].format, e.preparing[index].actions,
                                                       doc.tab_width, doc.indent > 0, doc.path);
            if e.preparing[index].chain < 0 { return Progress.Waiting; }
        }
        svc::select_save(e.preparing[index].chain);
        let progress = advance_server(e, wait, changed);
        if progress != Progress.Ready { return progress; }
        if svc::save_failure().len > 0 {
            // The status already names a server that has exited. A command
            // that waits for the save reports the bare error.
            if !wait && svc::save_failure() == svc::STREAM_CLOSED { return Progress.Ready; }
            var reason: u8[>..] = [];
            format(reason, if wait { "" } else { "Async job failed: " }, svc::save_failure());
            fail(e, reason);
            return Progress.Failed;
        }
    }
    if e.preparing[index].external && !advance_formatter(e, index, wait) { return Progress.Waiting; }
    if finish_preparation(e, e.preparing[index]) { Progress.Ready } else { Progress.Failed }
}

// A nonblocking pass applies the edits that are available and then yields
// to normal terminal input. On exit or a dependent command, finish the
// outstanding requests on the same connections, in order.
fn advance_saves(e: Editor&, wait: bool, changed: bool&, limit: i64 = -1) -> bool {
    var remaining = limit;
    var success = true;
    var errors: u8[>..] = [];
    var i = 0;
    while i < e.preparing.len && remaining != 0 {
        let progress = advance_save(e, i, wait, changed);
        if progress == Progress.Waiting { i++; continue; }
        remove_preparation(e, i);
        changed = true;
        if i < remaining { remaining--; }
        // An earlier save may have waited for what this one held.
        if wait { i = 0; }
        if progress == Progress.Failed {
            if errors.len > 0 { errors.append(", "); }
            errors.append(e.status);
            success = false;
        }
    }
    if !success { fail(e, errors); }
    success
}

fn save_tick(e: Editor&) -> bool {
    if e.preparing.len == 0 || svc::busy() { return false; }
    var changed = false;
    let _ = advance_saves(e, false, changed);
    changed
}

fn wait_for_saves(e: Editor&, id: i64 = -1, name: const u8[:] = "", renames: bool = false) -> bool {
    // Saves are finished in order. Drain through the last matching job,
    // leaving unrelated later requests queued.
    var limit = 0;
    for request, i in e.preparing {
        if request.manual { continue; }
        if renames && (!request.explicit || request.name == e.docs[request.doc].path) { continue; }
        if (id < 0 && name.len == 0) || id == request.doc || (name.len > 0 && name == request.name) { limit = i+1; }
    }
    var changed = false;
    var ok = true;
    if limit > 0 { ok = advance_saves(e, true, changed, limit); }
    collect_writes(e, true, id, name) && ok
}

// Save-as assigns its path only after the new file reaches disk. Resolve
// both names before opening or closing a buffer by name. Manual formatters
// cannot change the path and may still be cancelled by close_buffer.
fn resolve_pending_path(e: Editor&, file: const u8[:]) -> bool {
    if e.preparing.len == 0 && e.writes.len == 0 { return true; }
    var name: u8[>..] = [];
    if !path::canonicalize(file, name) { fail(e, "Invalid path"); return false; }
    let id = document_id(e, name);
    wait_for_saves(e, id, name, true)
}

// Manual :format jobs make no disk changes. Discard them on close,
// including a child that has yet to consume its input.
fn discard_formats(e: Editor&, id: i64 = -1) {
    var keep = 0;
    for request, i in e.preparing {
        if request.manual && (id < 0 || request.doc == id) {
            release_preparation(request);
        } else {
            e.preparing[keep] = request;
            keep++;
        }
    }
    e.preparing.pop_n(e.preparing.len-keep);
}

fn format_document(e: Editor&) -> bool {
    if !formatter::available(e.docs[e.doc].language) { return false; }
    var job = SavePreparation { doc: e.doc, explicit: false, force: false, format: false,
                                actions: false, external: true, manual: true, background: e.async_writes, .. };
    job.name.append(e.docs[e.doc].path);
    e.preparing.push(job);
    var changed = false;
    let _ = advance_saves(e, !e.async_writes, changed);
    true
}

fn save(e: Editor&, file: const u8[:], force: bool, format_on_save: bool = true, code_actions: bool = true,
        background: bool = false, command: const u8[:] = "", supplied: bool = false) -> bool {
    let async = background && e.async_writes;
    // An earlier save that fails does not stop this one. A command that waits
    // for both reports the first failure.
    var earlier: u8[>..] = [];
    if async { let _ = collect_writes(e, true, e.doc); }
    else if !wait_for_saves(e) { earlier.append(e.status); }
    let ok = start_save(e, file, force, format_on_save, code_actions, async, command, supplied);
    if earlier.len == 0 { return ok; }
    fail(e, earlier);
    false
}

fn start_save(e: Editor&, file: const u8[:], force: bool, format_on_save: bool, code_actions: bool,
              async: bool, command: const u8[:], supplied: bool) -> bool {
    // Helix normalizes the current revision before submitting a save,
    // even if the destination check or a deferred formatter then fails.
    normalize_write(e);
    checkpoint(e);
    var name: u8[>..] = [];
    if file.len == 0 {
        // An explicitly empty argument resolves to the current directory.
        // Never substitute the active file, including for :w! and :wq.
        if supplied {
            let saved = path::Metadata { mtime: e.docs[e.doc].last_disk.mtime, .. };
            fail(e, disk::refusal(e.cwd, path::metadata(e.cwd), saved, force));
            return false;
        }
        name.append(e.docs[e.doc].path);
        if name.len == 0 {
            var msg: u8[>..] = [];
            if format_on_save && e.config.auto_format { msg.append("Error saving: "); }
            else if command.len > 0 { format(msg, "'", command, "': "); }
            msg.append("Can't save with no path set!");
            fail(e, msg);
            return false;
        }
    } else if !path::canonicalize(file, name) {
        // Helix checks the parent before testing a destination's writability.
        // An expanded NUL can make either step fail, even on a forced write.
        if !contains(file, 0) { fail(e, "Invalid path"); }
        else if contains(path::parent(file), 0) {
            fail(e, if force { path::UNEXPECTED_NUL } else { disk::MISSING_PARENT });
        } else if !force && !path::metadata(path::parent(file)).exists { fail(e, disk::MISSING_PARENT); }
        else { fail(e, "Path is read only"); }
        return false;
    }
    // Helix prepares two saves of one document side by side.
    if !async || document_id(e, name) != e.doc { let _ = wait_for_saves(e, -1, name); }
    let id = document_id(e, name);
    if id >= 0 && id != e.doc { fail(e, "A buffer for this file is already open"); return false; }
    let doc = e.docs[e.doc];
    if doc.language >= 0 {
        let lang = syntax::language(doc.language);
        let format = format_on_save && e.config.auto_format && lang.auto_format;
        let external = format && formatter::available(doc.language);
        var server = false;
        if e.service_active && e.config.lsp && doc.path.len > 0 && (code_actions || (format && !external)) {
            sync_services(e);
            server = svc::save_available(format && !external, code_actions, doc.path);
        }
        if external || server {
            var job = SavePreparation { doc: e.doc, explicit: file.len > 0, force: force,
                                        format: server && format && !external, actions: server && code_actions,
                                        external: external, background: async, .. };
            job.name.append(name);
            e.preparing.push(job);
            var changed = false;
            return advance_saves(e, !async, changed);
        }
    }
    write_snapshot(e, e.doc, name, force, async)
}

fn save_all(e: Editor&, force: bool, format_on_save: bool = true, scratch: bool = true,
            code_actions: bool = true, background: bool = false) -> bool {
    var visit = begin_visit(e);
    var ok = true;
    var errors: u8[>..] = [];
    var untitled = 0;
    if scratch && !force {
        for doc in e.docs { if doc.active && doc.path.len == 0 && hx::modified(doc.branch) { untitled++; } }
    }
    var named = false;
    // An unsaved scratch buffer stops :wqa before it waits for the others.
    let queue = background || untitled > 0;
    for i in e.docs.len {
        if !e.docs[i].active || !hx::modified(e.docs[i].branch) || e.docs[i].path.len == 0 { continue; }
        visit_document(e, visit, i);
        if !save(e, "", force, format_on_save, code_actions, queue) {
            if errors.len > 0 { errors.append(", "); }
            errors.append(e.status);
            ok = false;
        } else { named = true; }
    }
    finish_visit(e, visit);
    if !ok { fail(e, errors); }
    else if untitled > 0 {
        // An ordinary :wa queues named saves even when there are
        // unsaved scratch buffers. Their notifications arrive last.
        if !named || !background || e.async_writes {
            errors.append(if background { "'write-all': [" } else { "'write-quit-all': [" });
            for i in untitled {
                if i > 0 { errors.append(", "); }
                errors.append("\"cannot write a buffer without a filename\"");
            }
            errors.push(']');
            fail(e, errors);
        }
        ok = false;
    }
    ok
}

fn move_prefix(force: bool) -> const u8[:] { if force { "'move!': " } else { "'move': " } }

fn move_error(e: Editor&, force: bool, error: const u8[:], status: i64 = 0) -> bool {
    var msg: u8[>..] = [];
    format(msg, move_prefix(force), error);
    if status < 0 { path::os_error(msg, status); }
    fail(e, msg);
    false
}

let MISSING_MOVE_PARENT = "can't move file, parent directory does not exist (use :mv! to create it)";

fn move_file(e: Editor&, dest: const u8[:], force: bool) -> bool {
    if !wait_for_saves(e) { return false; }
    let doc = e.docs[e.doc];
    if doc.path.len == 0 {
        return move_error(e, force, "Scratch buffer cannot be moved. Use :write instead");
    }
    if dest.len == 0 {
        // An empty path does not pass the directory check in move_buffer_impl.
        // Never attempt to replace the working directory with the source file.
        return move_error(e, force, "Could not move file: Directory not empty (os error 39)");
    }
    var target: u8[>..] = [];
    if !path::canonicalize(dest, target) {
        if !contains(dest, 0) { fail(e, "Invalid path"); return false; }
        if path::metadata(doc.path, false).exists {
            let dir = path::parent(dest);
            if contains(dir, 0) {
                return move_error(e, force, if force { path::UNEXPECTED_NUL } else { MISSING_MOVE_PARENT });
            }
            if !force && (path::single_component(dest) || !path::metadata(dir).exists) {
                return move_error(e, force, MISSING_MOVE_PARENT);
            }
        }
        var error: u8[>..] = [];
        format(error, "Could not move file: ", path::UNEXPECTED_NUL);
        return move_error(e, force, error);
    }
    let directory = path::directory(target);
    if directory {
        if !ends_with(target, "/") { target.push('/'); }
        target.append(path::basename(doc.path));
    }
    // move_buffer_impl checks the parent of the supplied path before
    // canonicalizing it. A bare filename has an empty parent on Linux.
    if path::metadata(doc.path, false).exists {
        let dir = path::parent(target);
        let parent = path::metadata(dir);
        if parent.exists && !path::directory(parent) {
            return move_error(e, force, "Could not move file: Not a directory (os error 20)");
        }
        let missing = (!directory && path::single_component(dest)) || !parent.exists;
        if missing {
            if !force { return move_error(e, false, MISSING_MOVE_PARENT); }
            let rc = path::mkdir_all_result(dir);
            if rc < 0 { return move_error(e, true, "", rc); }
        }
    }
    if target == doc.path { return true; }
    if document_id(e, target) >= 0 { return move_error(e, force, "A buffer for this file is already open"); }
    var old: u8[>..] = [];
    old.append(doc.path);
    var error: u8[>..] = [];
    if move_document(e, old, target, error) { return true; }
    var message: u8[>..] = [];
    format(message, "Could not move file: ", error);
    move_error(e, force, message)
}
