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
import stdx.remove;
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
import lsp.file_requests;

let IRREGULAR_FILE = "path must be a regular file, symlink, or directory";

// On failure the status is the text of Helix's DocumentOpenError. Commands
// add their own context to it.
fn read_document(e: Editor&, name: const u8[:], meta: path::Metadata, preferred: const u8[:],
                 text: u8[>..]&, label: u8[>..]&, bom: bool&, active: bool = false) -> bool {
    if !path::regular(meta) { fail(e,IRREGULAR_FILE); return false; }
    if meta.size < 0 || meta.size > unix::document_limit() {
        fail(e,"File exceeds the document size limit for this build");
        return false;
    }
    var start = if active { hx::window_prefix(meta.size,unix::document_limit()) } else { 0 };
    let status = disk::read_prefixed(name,meta,text,start);
    if status < 0 {
        var reason: u8[>..] = [];
        path::os_error(reason,status);
        fail(e,reason);
        return false;
    }
    let decoded = if active { encoding::decode_window(text,preferred,label,bom,start) }
                  else { encoding::decode_in_place(text,preferred,label,bom) };
    if !decoded {
        fail(e,if text.len > unix::document_limit() { "Decoded text exceeds the document size limit for this build" }
               else { "Could not decode file with the requested encoding" });
        return false;
    }
    if active { e.window = hx::TextWindow { start,unix::document_limit() }; }
    return true;
}

fn load_document(e: Editor&, file: const u8[:]) -> i64 {
    var name: u8[>..] = [];
    if !path::canonicalize(file,name) { fail(e,"Invalid path"); return -1; }
    if !collect_writes(e,true,-1,name) { return -1; }
    let existing = document_id(e,name);
    if existing >= 0 { return existing; }
    let meta = path::metadata(name);
    var text: u8[>..] = [];
    var label: u8[>..] = [];
    var bom = false;
    let settings = if e.config.editor_config { ec::lookup(name) } else { ec::Settings {} };
    let preferred = ec::charset(settings);
    // At startup the editable array is still empty. Read the first
    // file directly into it, bypassing the inactive document pool.
    let first = e.docs.len == 0 && e.doc < 0 && meta.exists;
    if first {
        if !read_document(e,name,meta,preferred,e.text_bytes,label,bom,true) { return -1; }
    } else if meta.exists {
        if !read_document(e,name,meta,preferred,text,label,bom) { return -1; }
    } else {
        let ending = settings.line_ending;
        let crlf = if ending >= 0 { ending == 1 } else { e.config.default_crlf };
        text.append(if crlf { "\r\n" } else { "\n" });
    }
    let id = if first { new_buffer(e,name,active_text(e),true,settings) }
             else { new_buffer(e,name,text,false,settings) };
    if id < 0 { return -1; }
    hxlog::record(hxlog::INFO,"helix_view::document",if meta.exists { "Opened " } else { "New file " },name);
    let doc .= e.docs[id];
    if meta.exists { doc.last_disk = meta; }
    doc.readonly = disk::readonly(name);
    // An explicit charset determines the output encoding and clears
    // the output BOM flag. The decoder still honors a BOM on input.
    doc.bom = bom && preferred.len == 0;
    if preferred.len > 0 { doc.encoding.clear(); doc.encoding.append(preferred); }
    else if label.len > 0 { doc.encoding.clear(); doc.encoding.append(label); }
    return id;
}

// The caller explains why a file did not open. An empty reason means that
// an earlier save failed, which the status already reports.
fn open_path(e: Editor&, file: const u8[:], split: i64, reason: u8[>..]&) -> bool {
    if !resolve_pending_path(e,file) { return false; }
    if open_resolved(e,file,hx::Position {},split) { return true; }
    reason.append(e.status);
    return false;
}

// A server callback already owns the result slot used for save actions.
// Only user opens can drive another service request to completion.
fn open_resolved(e: Editor&, file: const u8[:], pos: hx::Position, split: i64) -> bool {
    let id = load_document(e,file);
    if id < 0 { return false; }
    switch(e,id,split);
    if pos.row > 0 || pos.col > 0 {
        select(e,hx::point(hx::pos_at_coords(active_text(e),pos,true)));
    }
    return true;
}

fn replace_document(e: Editor&, text: const u8[:]) -> bool {
    if active_text(e) == text { return true; }
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(active_text(e),text,changes);
    var t = hx::Transaction {};
    for c in changes { hx::change(t,c.start,c.end,text[c.a..c.b]); }
    return apply(e,t);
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
    return BufferVisit { current:e.doc, focus:e.tree.focus, mode:e.mode,
                         restore_cursor:e.restore_cursor, follow:e.follow, .. };
}

fn visit_document(e: Editor&, visit: BufferVisit&, id: i64) {
    var view = visit.focus;
    if id != visit.current && state_index(e,view,id) < 0 {
        for s in e.views {
            if s.doc == id && tui::is_view(e.tree,s.view) { view = s.view; break; }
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
    let access = e.docs[id].last_access;
    activate(e,view,id);
    e.mode = Mode.Normal;
    e.docs[id].last_access = access;
}

fn finish_visit(e: Editor&, visit: BufferVisit&) {
    visit_document(e,visit,visit.current);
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
        debug::quoted(msg,path::display(doc.path,e.cwd,short));
        fail(e,msg);
        return false;
    }
    var text: u8[>..] = [];
    var name: u8[>..] = [];
    var bom = false;
    if !read_document(e,doc.path,meta,doc.encoding,text,name,bom) { return false; }
    checkpoint(e);
    if !replace_document(e,text) { return false; }
    checkpoint(e);
    let updated .= e.docs[e.doc];
    updated.last_disk = meta;
    updated.branch.saved = updated.branch.current;
    updated.readonly = disk::readonly(doc.path);
    // A BOM can select the decoder for this read. As in reload_text,
    // retain the document's chosen output encoding and original BOM flag.
    detect_indent_and_line_ending(updated,active_text(e));
    if e.service_active { svc::reload_git(updated.path,updated.encoding); }
    refresh_pairs(e);
    return true;
}

fn set_encoding(e: Editor&, label: const u8[:], specified: bool) -> bool {
    if !specified {
        let enc = e.docs[e.doc].encoding;
        if encoding::utf8(enc) { message(e,"UTF-8"); }
        else if starts_with(enc,"utf-") {
            var name: u8[>..] = [];
            for c in enc { name.push(if c >= 'a' && c <= 'z' { c-32 } else { c }); }
            message(e,name);
        } else { message(e,enc); }
        return true;
    }
    let canonical = encoding::for_label(label);
    if canonical.len == 0 { return false; }
    let doc .= e.docs[e.doc];
    doc.encoding.clear();
    doc.encoding.append(canonical);
    e.synced_revision = -1;
    return true;
}

// Use ordinary transactions so save-time normalization is undoable, and
// every selection (including those in other views) stays on a valid gap.
fn normalize_write(e: Editor&) {
    let doc = e.docs[e.doc];
    if doc.editor_config.trim_trailing == 1 || (doc.editor_config.trim_trailing < 0 && e.config.trim_trailing) {
        var t = hx::Transaction {};
        var p = 0;
        while p < active_text(e).len {
            let end = hx::line_end(active_text(e),p);
            var q = end;
            while q > p && hx::char_is_whitespace(hx::char_before(active_text(e),q)) { q = hx::prev_char(active_text(e),q); }
            hx::delete(t,q,end);
            p = hx::next_line(active_text(e),end);
        }
        let _ = apply(e,t);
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
            hx::delete(t,end,active_text(e).len);
            let _ = apply(e,t);
        }
    }
    if (doc.editor_config.insert_final_newline == 1 || (doc.editor_config.insert_final_newline < 0 && e.config.insert_final_newline)) &&
        active_text(e).len > 0 && hx::get_line_ending(active_text(e)).len == 0 {
        var t = hx::Transaction {};
        hx::change(t,active_text(e).len,active_text(e).len,eol(doc));
        let _ = apply(e,t);
    }
}

// Resource edits and :move share path bookkeeping. A document can have
// unsaved edits or have been opened before its file existed on disk.
fn rename_path(e: Editor&, source: const u8[:], target: const u8[:], overwrite: bool,
               directory: bool = false, prefix: const u8[:] = "") -> bool {
    if source == target { return true; }
    let id = document_id(e,source);
    if document_id(e,target) >= 0 { fail(e,"A buffer for this file is already open"); return false; }
    if target.len >= 4096 {
        var msg: u8[>..] = [];
        format(msg,prefix,"Could not move file: ");
        path::os_error(msg,-36);
        fail(e,msg);
        return false;
    }
    let on_disk = path::metadata(source,false).exists;
    if on_disk {
        let rc = if overwrite { unix::hx_replace(source,target) } else { unix::hx_rename_new(source,target) };
        if rc < 0 {
            var msg: u8[>..] = [];
            format(msg,prefix,"Could not move file: ");
            path::os_error(msg,rc);
            fail(e,msg);
            return false;
        }
    } else if id < 0 || path::metadata(target,false).exists {
        fail(e,"Cannot move a missing file onto another file");
        return false;
    }
    queue_file_event(e,source,target,false,false,directory);
    hxlog::record(hxlog::INFO,"helix_view::editor","Moved file to ",target);
    if directory {
        // Preserve the document IDs, text, history and selections. Servers
        // receive one directory operation, then close and reopen each URI.
        for i in e.docs.len {
            if !e.docs[i].active || !path::in_tree(e.docs[i].path,source) { continue; }
            var name: u8[>..] = [];
            name.append(target);
            name.append(e.docs[i].path[source.len..]);
            unregister_file(e,i);
            assign_path(e,i,name);
        }
    } else if id >= 0 { assign_path(e,id,target); }
    return true;
}

// Resource operations must run in documentChanges order. Verify each
// entry immediately before mutation, including inodes created in this
// same request. Buffers for newly created files follow subsequent moves.
fn apply_resources(e: Editor&, ids: i64[>..]&) -> bool {
    for step in svc::result.operations {
        if step.kind == svc::Operation.Rename {
            let r = svc::result.renames[step.index];
            let from = svc::result.paths[r.old_a..r.old_b];
            let to = svc::result.paths[r.new_a..r.new_b];
            let source = svc::expected_resource(r.source);
            let target = svc::expected_resource(r.target);
            if !svc::same_resource(path::metadata(from,false),source) ||
               !svc::same_resource(path::metadata(to,false),target) {
                fail(e,"Workspace edit cancelled: a rename path changed");
                return false;
            }
            if !rename_path(e,from,to,r.overwrite && target.exists,r.directory) { return false; }
        } else if step.kind == svc::Operation.Create {
            let r = svc::result.creates[step.index];
            let target = svc::result.paths[r.path_a..r.path_b];
            let prior = svc::expected_resource(r.source);
            if document_id(e,target) >= 0 || !svc::same_resource(path::metadata(target,false),prior) {
                fail(e,"Workspace edit cancelled: destination changed");
                return false;
            }
            if r.directory {
                if unix::hx_mkdir(target) != 0 { fail(e,"Could not create parent directory"); return false; }
            } else {
                let ok,overwritten = disk::create_empty(target,r.overwrite && prior.exists);
                if !ok { fail(e,"Could not create file for workspace edit"); return false; }
                queue_file_event(e,"",target,false,overwritten);
            }
            let created = path::metadata(target,false);
            if (created.mode & 0xf000) != (if r.directory { 0x4000 } else { 0x8000 }) {
                fail(e,"Workspace edit cancelled: created entry changed");
                return false;
            }
            svc::result.creates[step.index].created = created;
            for file,i in svc::result.files {
                if file.creation != step.index { continue; }
                let id = load_document(e,target);
                if id < 0 { return false; }
                if stored_text(e.docs[id]).len > 0 { fail(e,"Workspace edit cancelled: a file changed"); return false; }
                ids[i] = id;
            }
        } else {
            let r = svc::result.deletes[step.index];
            let target = svc::result.paths[r.path_a..r.path_b];
            if !disk::remove_path(target,svc::expected_resource(r.source),r.recurse) {
                fail(e,"Could not delete file for workspace edit");
                return false;
            }
            for &doc in e.docs {
                if doc.active && path::in_tree(doc.path,target,r.directory) { doc.last_disk = path::Metadata {}; }
            }
            queue_file_event(e,target,"",true,false,r.directory);
        }
    }
    true
}

// Validate the server's base text before changing any buffer. Keep all
// edits undoable and unsaved just as if the user had typed them.
fn service_edits(e: Editor&) -> bool {
    if !collect_writes(e,true) { return false; }
    svc::will_resources();
    var ids: i64[>..] = [];
    let original = e.doc;
    let mode = e.mode;
    if !svc::valid_resources() {
        fail(e,"Workspace edit cancelled: a file changed");
        return false;
    }
    for &doc in e.docs {
        if doc.active && !svc::unshadowed(doc.path) {
            fail(e,"Workspace edit cancelled: destination invalid or already open");
            return false;
        }
    }
    for file in svc::result.files {
        let path = svc::result.paths[file.path_a..file.path_b];
        if file.creation >= 0 { ids.push(-1); continue; }
        let id = load_document(e,path);
        if id < 0 { return false; }
        let old = svc::result.original[file.old_a..file.old_b];
        let valid = if id == original { active_text(e) == old } else { stored_text(e.docs[id]) == old };
        if !valid { fail(e,"Workspace edit cancelled: a file changed"); return false; }
        ids.push(id);
    }
    var t = hx::Transaction {};
    for edit in svc::result.edits {
        hx::change(t,edit.start,edit.end,svc::result.data[edit.a..edit.b]);
    }
    if !hx::prepare(t,active_text(e).len) { fail(e,"Workspace edit cancelled: invalid changes"); return false; }
    // Reserve room for the entire edit before creating a file or changing
    // any text. History stores both sides of each replacement. Keep the
    // computed diffs for applying hidden documents after this check.
    var changes: diff::Change[>..] = [];
    var boundaries: i64[>..] = [];
    var growth = max(0,active_text(e).len+t.offset-e.docs[original].reserved_bytes);
    var undo = 2*t.data.len-t.offset;
    let limit = unix::document_limit();
    for file,i in svc::result.files {
        let old = svc::result.original[file.old_a..file.old_b];
        let new = svc::result.updated[file.new_a..file.new_b];
        let reserved = if ids[i] < 0 { 0 } else { e.docs[ids[i]].reserved_bytes };
        growth += max(0,new.len-reserved);
        var delta: diff::Change[>..] = [];
        diff::compare_ropes(old,new,delta);
        if delta.len > limit/32-changes.len {
            fail(e,"Workspace edit cancelled: too many changes");
            return false;
        }
        for c in delta { undo += c.end-c.start+c.b-c.a; }
        boundaries.push(changes.len);
        changes.append(delta);
    }
    boundaries.push(changes.len);
    if growth > limit-e.reserved_bytes {
        fail(e,"Edit exceeds the document size limit for this build");
        return false;
    }
    if undo > limit-e.history.data.len {
        fail(e,"Edit exceeds the undo history size limit for this build");
        return false;
    }
    if !apply_resources(e,ids) { return false; }
    if t.edits.len > 0 && !apply(e,t) { return false; }
    if svc::result.selections.len > 0 {
        e.ranges.clear();
        e.ranges.append(svc::result.selections);
        e.primary = svc::result.primary;
        normalize(e);
        e.follow = true;
    }
    if e.mode != Mode.Insert { checkpoint(e); }
    for file,i in svc::result.files {
        switch(e,ids[i],0,false);
        let text = svc::result.updated[file.new_a..file.new_b];
        var hidden = hx::Transaction {};
        for c in changes[boundaries[i]..boundaries[i+1]] { hx::change(hidden,c.start,c.end,text[c.a..c.b]); }
        if !apply(e,hidden) {
            switch(e,original,0,false);
            e.mode = mode;
            e.hidden_changed = true;
            return false;
        }
        checkpoint(e);
    }
    if e.doc != original { switch(e,original,0,false); e.mode = mode; e.hidden_changed = true; }
    return true;
}

// helix-term/src/commands/typed.rs::write_impl and write_all_impl.
// Each action operates on the result of the previous action. Use the
// document ID throughout so focus changes cannot redirect the write.
fn apply_format(e: Editor&, id: i64, manual: bool) -> bool {
    if formatter::current.message.len > 0 {
        if manual { fail(e,formatter::current.message); return false; }
        hxlog::record(hxlog::WARN,"helix_view::document","Formatter failed: ",formatter::current.message);
        return true;
    }
    // A delayed formatter must never discard intervening input.
    if e.docs[id].revision != formatter::current.revision { return true; }
    let original = e.doc;
    let mode = e.mode;
    let restore = e.restore_cursor;
    let follow = e.follow;
    let access = e.docs[original].last_access;
    let saved_access = e.docs[id].last_access;
    if original != id { switch(e,id,0,false); }
    let ok = replace_document(e,formatter::current.output);
    if ok {
        checkpoint(e);
        detect_indent_and_line_ending(e.docs[id],active_text(e));
    }
    if original != id {
        switch(e,original,0,false);
        e.docs[original].last_access = access;
        e.docs[id].last_access = saved_access;
        e.mode = mode;
        e.restore_cursor = restore;
        e.follow = follow;
        e.hidden_changed = true;
    }
    return ok;
}

fn finish_preparation(e: Editor&, request: SavePreparation) -> bool {
    let id = request.doc;
    if !e.docs[id].active { return true; }
    if request.external && !apply_format(e,id,request.manual) { return false; }
    if request.manual { return true; }
    var name: u8[>..] = [];
    if request.explicit { name.append(request.name); }
    else { name.append(e.docs[id].path); }
    let existing = document_id(e,name);
    if existing >= 0 && existing != id { fail(e,"A buffer for this file is already open"); return false; }
    return write_snapshot(e,id,name,request.force,request.background);
}

// A nonblocking pass either applies an available edit, completes a
// request or yields to normal terminal input. On exit or a dependent
// command, finish the outstanding request on the same connection.
fn advance_saves(e: Editor&, wait: bool, changed: bool&, limit: i64 = -1) -> bool {
    var remaining = limit;
    var success = true;
    var errors: u8[>..] = [];
    while e.preparing.len > 0 && remaining != 0 {
        let request = e.preparing[0];
        let id = request.doc;
        var ok = true;
        if !e.docs[id].active {
            if request.started { svc::cancel_save(); }
        } else {
            if !request.started {
                if request.format || request.actions {
                    let doc = e.docs[id];
                    svc::begin_save(request.format,request.actions,doc.tab_width,doc.indent > 0,doc.path);
                }
                e.preparing[0].started = true;
            }
            while svc::save_step(wait) {
                if !svc::has_workspace_edits() {
                    if !wait { return success; }
                    if svc::busy() {
                        fail(e,"Could not finish saving while a server response is pending");
                        svc::cancel_save();
                        ok = false;
                        break;
                    }
                    continue;
                }
                ok = service_edits(e);
                svc::edits_applied(ok);
                svc::clear_result();
                changed = true;
                if !ok { svc::cancel_save(); break; }
                sync_services(e);
            }
            if ok && request.external {
                if formatter::current.revision < 0 { formatter::start(e,id); }
                if !formatter::poll(wait) { return success; }
            }
            if ok { ok = finish_preparation(e,request); }
        }
        if request.external { formatter::cancel(); }
        changed = true;
        for i in 1..e.preparing.len { e.preparing[i-1] = e.preparing[i]; }
        e.preparing.pop_n(1);
        if remaining > 0 { remaining -= 1; }
        if !ok {
            if errors.len > 0 { errors.append(", "); }
            errors.append(e.status);
            success = false;
        }
    }
    if !success { fail(e,errors); }
    return success;
}

fn save_tick(e: Editor&) -> bool {
    if e.preparing.len == 0 || svc::busy() { return false; }
    var changed = false;
    let _ = advance_saves(e,false,changed);
    return changed;
}

fn wait_for_saves(e: Editor&, id: i64 = -1, name: const u8[:] = "", renames: bool = false) -> bool {
    // The formatting and code-action queue is ordered. Drain through
    // the last matching job, leaving unrelated later requests queued.
    var limit = 0;
    for request,i in e.preparing {
        if renames && (!request.explicit || request.name == e.docs[request.doc].path) { continue; }
        if (id < 0 && name.len == 0) || id == request.doc || (name.len > 0 && name == request.name) { limit = i+1; }
    }
    var changed = false;
    var ok = true;
    if limit > 0 { ok = advance_saves(e,true,changed,limit); }
    return collect_writes(e,true,id,name) && ok;
}

// Save-as assigns its path only after the new file reaches disk. Resolve
// both names before opening or closing a buffer by name. Manual formatters
// cannot change the path and may still be cancelled by close_buffer.
fn resolve_pending_path(e: Editor&, file: const u8[:]) -> bool {
    if e.preparing.len == 0 && e.writes.len == 0 { return true; }
    var name: u8[>..] = [];
    if !path::canonicalize(file,name) { fail(e,"Invalid path"); return false; }
    let id = document_id(e,name);
    return wait_for_saves(e,id,name,true);
}

// Manual :format jobs make no disk changes. Discard them on close,
// including a child that has yet to consume its input.
fn discard_formats(e: Editor&, id: i64 = -1) {
    var keep = 0;
    for request,i in e.preparing {
        if request.manual && (id < 0 || request.doc == id) {
            if i == 0 { formatter::cancel(); }
        } else {
            e.preparing[keep] = request;
            keep += 1;
        }
    }
    e.preparing.pop_n(e.preparing.len-keep);
}

fn format_document(e: Editor&) -> bool {
    if !formatter::available(e.docs[e.doc].language) { return false; }
    var job = SavePreparation { doc:e.doc, explicit:false, force:false, format:false,
                                actions:false, external:true, manual:true, background:e.async_writes, .. };
    job.name.append(e.docs[e.doc].path);
    e.preparing.push(job);
    var changed = false;
    let _ = advance_saves(e,!e.async_writes,changed);
    return true;
}

fn save(e: Editor&, file: const u8[:], force: bool, format_on_save: bool = true, code_actions: bool = true,
        background: bool = false, command: const u8[:] = "", supplied: bool = false) -> bool {
    let async = background && e.async_writes;
    if !wait_for_saves(e,if async { e.doc } else { -1 }) && !force { return false; }
    // Helix normalizes the current revision before submitting a save,
    // even if the destination check or a deferred formatter then fails.
    normalize_write(e);
    checkpoint(e);
    var name: u8[>..] = [];
    if file.len == 0 {
        // An explicitly empty argument resolves to the current directory.
        // Never substitute the active file, including for :w! and :wq.
        if supplied {
            let saved = path::Metadata { mtime:e.docs[e.doc].last_disk.mtime, .. };
            fail(e,disk::refusal(e.cwd,path::metadata(e.cwd),saved,force));
            return false;
        }
        name.append(e.docs[e.doc].path);
        if name.len == 0 {
            var msg: u8[>..] = [];
            if format_on_save && e.config.auto_format { msg.append("Error saving: "); }
            else if command.len > 0 { format(msg,"'",command,"': "); }
            msg.append("Can't save with no path set!");
            fail(e,msg);
            return false;
        }
    } else if !path::canonicalize(file,name) {
        // Helix checks the parent before testing a destination's writability.
        // An expanded NUL can make either step fail, even on a forced write.
        if !contains(file,0) { fail(e,"Invalid path"); }
        else if contains(path::parent(file),0) {
            fail(e,if force { path::UNEXPECTED_NUL } else { disk::MISSING_PARENT });
        } else if !force && !path::metadata(path::parent(file)).exists { fail(e,disk::MISSING_PARENT); }
        else { fail(e,"Path is read only"); }
        return false;
    }
    if !wait_for_saves(e,-1,name) && !force { return false; }
    let id = document_id(e,name);
    if id >= 0 && id != e.doc { fail(e,"A buffer for this file is already open"); return false; }
    let doc = e.docs[e.doc];
    if doc.language >= 0 {
        let lang = syntax::language(doc.language);
        let format = format_on_save && e.config.auto_format && lang.auto_format;
        let external = format && formatter::available(doc.language);
        var server = false;
        if e.service_active && e.config.lsp && doc.path.len > 0 && (code_actions || (format && !external)) {
            sync_services(e);
            server = svc::save_available(format && !external,code_actions,doc.path);
        }
        if external || server {
            var job = SavePreparation { doc:e.doc, explicit:file.len > 0, force:force,
                                        format:server && format && !external, actions:server && code_actions,
                                        external:external, background:async, .. };
            job.name.append(name);
            e.preparing.push(job);
            var changed = false;
            return advance_saves(e,!async,changed);
        }
    }
    return write_snapshot(e,e.doc,name,force,async);
}

fn save_all(e: Editor&, force: bool, format_on_save: bool = true, scratch: bool = true,
            code_actions: bool = true, background: bool = false) -> bool {
    var visit = begin_visit(e);
    var ok = true;
    var errors: u8[>..] = [];
    var untitled = 0;
    var named = false;
    for i in e.docs.len {
        if !e.docs[i].active || !hx::modified(e.docs[i].branch) { continue; }
        if e.docs[i].path.len == 0 {
            if scratch && !force { untitled++; }
            continue;
        }
        visit_document(e,visit,i);
        if !save(e,"",force,format_on_save,code_actions,background) {
            if errors.len > 0 { errors.append(", "); }
            errors.append(e.status);
            ok = false;
        } else { named = true; }
    }
    finish_visit(e,visit);
    if !ok { fail(e,errors); }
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
            fail(e,errors);
        }
        ok = false;
    }
    return ok;
}

fn move_prefix(force: bool) -> const u8[:] { if force { "'move!': " } else { "'move': " } }

fn move_error(e: Editor&, force: bool, error: const u8[:], status: i64 = 0) -> bool {
    var msg: u8[>..] = [];
    format(msg,move_prefix(force),error);
    if status < 0 { path::os_error(msg,status); }
    fail(e,msg);
    return false;
}

let MISSING_MOVE_PARENT = "can't move file, parent directory does not exist (use :mv! to create it)";

fn move_file(e: Editor&, dest: const u8[:], force: bool) -> bool {
    if !wait_for_saves(e) { return false; }
    let doc = e.docs[e.doc];
    if doc.path.len == 0 {
        return move_error(e,force,"Scratch buffer cannot be moved. Use :write instead");
    }
    if dest.len == 0 {
        // An empty path does not pass the directory check in move_buffer_impl.
        // Never attempt to replace the working directory with the source file.
        return move_error(e,force,"Could not move file: Directory not empty (os error 39)");
    }
    var target: u8[>..] = [];
    if !path::canonicalize(dest,target) {
        if !contains(dest,0) { fail(e,"Invalid path"); return false; }
        if path::metadata(doc.path,false).exists {
            let dir = path::parent(dest);
            if contains(dir,0) {
                return move_error(e,force,if force { path::UNEXPECTED_NUL } else { MISSING_MOVE_PARENT });
            }
            if !force && (path::basename(dest) == dest || !path::metadata(dir).exists) {
                return move_error(e,force,MISSING_MOVE_PARENT);
            }
        }
        var error: u8[>..] = [];
        format(error,"Could not move file: ",path::UNEXPECTED_NUL);
        return move_error(e,force,error);
    }
    let directory = path::directory(target);
    if directory {
        if !ends_with(target,"/") { target.push('/'); }
        target.append(path::basename(doc.path));
    }
    // move_buffer_impl checks the parent of the supplied path before
    // canonicalizing it. A bare filename has an empty parent on Linux.
    if path::metadata(doc.path,false).exists {
        let dir = path::parent(target);
        let parent = path::metadata(dir);
        if parent.exists && !path::directory(parent) {
            return move_error(e,force,"Could not move file: Not a directory (os error 20)");
        }
        let missing = (!directory && path::basename(dest) == dest) || !parent.exists;
        if missing {
            if !force { return move_error(e,false,MISSING_MOVE_PARENT); }
            let rc = path::mkdir_all_result(dir);
            if rc < 0 { return move_error(e,true,"",rc); }
        }
    }
    if target == doc.path { return true; }
    var old: u8[>..] = [];
    old.append(doc.path);
    if e.service_active {
        sync_services(e);
        svc::will_move(old,target);
        if svc::has_workspace_edits() {
            let ok = service_edits(e);
            svc::edits_applied(ok);
            svc::clear_result();
            if !ok { return false; }
            sync_services(e);
        }
    }
    return rename_path(e,old,target,true,false,move_prefix(force));
}
