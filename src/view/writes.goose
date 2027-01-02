// helix-view/src/editor.rs and helix-term/src/application.rs. Apply a
// DocumentSavedEvent to the document that scheduled it, even after focus
// has moved elsewhere.
namespace editor;
import os;
import core.position;
import core.line_ending;
import loader.editorconfig;
import platform.linux;
import stdx.path;
import stdx.fs;
import stdx.write_job;
import term.logging;
import view.document;
import view.editor;
import view.workspace;
import view.encoding;
import view.sync;
import lsp.services;

fn assign_path(e: Editor&, id: i64, target: const u8[:]) {
    let workspace = remember_workspace(e, target);
    let doc .= e.docs[id];
    doc.workspace = workspace;
    let contents = if id == e.doc { active_text(e)[..] } else { stored_text(doc) };
    if doc.path.len > 0 { remember_save(e, id); }
    doc.path.clear();
    doc.path.append(target);
    doc.readonly = disk::readonly(doc.path);
    if e.config.editor_config { doc.editor_config = ec::lookup(doc.path); }
    detect(doc, contents);
    if id == e.doc { e.synced_doc = -1; refresh_pairs(e); }
    else { e.hidden_changed = true; }
}

fn remember_save(e: Editor&, id: i64) {
    let doc .= e.docs[id];
    for &entry in e.save_times {
        if entry.doc == id && entry.path == doc.path { entry.mtime = doc.last_disk.mtime; return; }
    }
    let entry .= e.save_times.push(SaveTime { doc: id, mtime: doc.last_disk.mtime, .. });
    entry.path.append(doc.path);
}

// The state of the destination that a save may replace. An unopened file
// must be older than the last save of this document, as in the fork. The
// document's own file must be unchanged.
fn expected_file(e: const Editor&, id: i64, name: const u8[:]) -> path::Metadata {
    let doc .= e.docs[id];
    if doc.path == name { return doc.last_disk; }
    for &entry in e.save_times {
        if entry.doc == id && entry.path == name { return path::Metadata { mtime: entry.mtime, .. }; }
    }
    path::Metadata { mtime: doc.last_disk.mtime, .. }
}

// helix-term/src/application.rs::handle_document_write. Report the
// UTF-8 snapshot size, including a final empty line, before transcoding.
fn written_size(out: u8[>..]&, bytes: i64) {
    if bytes < 1024 { format(out, bytes, "B"); return; }
    let suffix = ["KiB", "MiB", "GiB"];
    let size = (bytes as f32) as i64;
    var unit = 1024;
    var i = 0;
    while i < 2 && size >= 1024*unit { unit *= 1024; i += 1; }
    // A one-decimal Rust Display rounds ties to even.
    var tenths = size*10/unit;
    let rest = size*10%unit;
    if rest*2 > unit || (rest*2 == unit && tenths%2 == 1) { tenths += 1; }
    format(out, tenths/10, ".", tenths%10, suffix[i]);
}

fn complete_write(e: Editor&, job: SaveJob, meta: path::Metadata) {
    let id = job.doc;
    svc::wrote(job.notice, e.docs[id].active);
    if !e.docs[id].active { return; }
    let renamed = e.docs[id].path != job.name;
    if renamed { unregister_file(e, id); }
    e.docs[id].last_disk = meta;
    // Edits made while the writer was active must remain dirty. Undoing
    // them returns to the exact checkpoint that reached the filesystem.
    e.docs[id].branch.saved = job.branch;
    e.docs[id].readonly = false;
    if renamed { assign_path(e, id, job.name); }
    let first = e.event_paths.len;
    e.event_paths.append(job.name);
    e.saved_docs.push(SavedDocument { doc: id, first: first, end: e.event_paths.len, created: job.created });
    hxlog::record(hxlog::INFO, "helix_view::document", "Saved ", job.name);
    clear_status(e);
    var short: u8[>..] = [];
    format(e.status, "'", path::display(job.name, e.cwd, short), "' written, ", job.lines, "L ");
    written_size(e.status, job.bytes);
}

// A path change, close or subsequent write needs the earlier result.
// Unrelated documents can continue saving in the background.
fn collect_writes(e: Editor&, wait: bool, doc: i64 = -1, target: const u8[:] = "") -> bool {
    if e.writes.len == 0 { return true; }
    var errors: u8[>..] = [];
    var err: u8[>..] = [];
    var i = 0;
    while i < e.writes.len {
        let job = e.writes[i];
        if (doc >= 0 || target.len > 0) && job.doc != doc && job.name != target { i += 1; continue; }
        var meta = path::Metadata {};
        err.clear();
        if !disk::finish(job.writer, wait, meta, err) { i += 1; continue; }
        for j in i+1..e.writes.len { e.writes[j-1] = e.writes[j]; }
        e.writes.pop_n(1);
        if err.len == 0 { complete_write(e, job, meta); }
        else {
            svc::wrote(job.notice, false);
            if errors.len > 0 { errors.append(", "); }
            errors.append(err);
        }
    }
    if errors.len == 0 { return true; }
    fail(e, errors);
    false
}

// Saves that run beside the editor, and the formatters before them.
fn watch_saves(e: const Editor&, w: unix::Wakeups&) {
    for &job in e.writes { unix::watch(w, job.writer.fd); }
    for task in e.preparing {
        if task.formatter < 0 || !formatter::watch(task.formatter, w) { unix::wake_within(w, 5); }
    }
}

fn write_tick(e: Editor&) -> bool {
    let count = e.writes.len;
    if count == 0 { return false; }
    let _ = collect_writes(e, false);
    e.writes.len != count
}

fn write_snapshot(e: Editor&, id: i64, name: const u8[:], force: bool, background: bool) -> bool {
    if id == e.doc { checkpoint(e); }
    if e.service_active { sync_services(e); }
    let doc = e.docs[id];
    let contents = if id == e.doc { active_text(e)[..] } else { stored_text(doc) };
    var converted: u8[>..] = [];
    let direct = !doc.bom && encoding::utf8(doc.encoding);
    if !direct && !encoding::encode(contents, doc.encoding, doc.bom, converted, true) {
        fail(e, if converted.len > unix::document_limit() { "Encoded file exceeds the document size limit for this build" }
               else { disk::UNREPRESENTABLE });
        return false;
    }
    let expected = expected_file(e, id, name);
    var job = SaveJob { doc: id, branch: doc.branch.current,
                        lines: hx::line_count(contents, doc.revision), bytes: contents.len,
                        created: false, .. };
    // Editor::save checks symlink_metadata after any earlier save has
    // finished. Only ENOENT counts as a new directory entry.
    if e.service_active {
        let _, status = path::metadata_result(name, false);
        job.created = status == unix::ENOENT;
    }
    job.name.append(name);
    if e.service_active && doc.path.len > 0 {
        if id == e.doc { job.notice = svc::writing(doc.path, active_text(e)); }
        else { job.notice = svc::writing(doc.path, stored_text(doc)); }
    }
    let data = if !direct { converted[..] } else if id == e.doc { active_text(e)[..] } else { stored_text(doc) };
    let atomic = e.config.atomic_save;
    // Limit simultaneous forks for a large :write-all. A synchronous
    // fallback also keeps saving available if the OS cannot fork.
    if background && e.async_writes && e.writes.len < 4 {
        job.writer = disk::submit(name, data, expected, force, atomic, direct);
        if job.writer.pid > 0 { e.writes.push(job); return true; }
    }
    var err: u8[>..] = [];
    if direct && !encoding::valid_utf8(data) { fail(e, disk::UNREPRESENTABLE); return false; }
    if !disk::save(name, data, expected, force, atomic, err) {
        svc::wrote(job.notice, false);
        fail(e, err);
        return false;
    }
    complete_write(e, job, path::metadata(name));
    true
}
