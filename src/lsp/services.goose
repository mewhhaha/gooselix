// Cooperative background services share the terminal event loop. No service
// keeps a reference into an editor buffer between calls.
namespace svc;

import loader.toml_tree;

import lsp.handlers;
import lsp.file_requests;
import lsp.save_notifications;
import vcs.service;
import dap.lib;
import term.commands.command;
import stdx.bytes;

fn lsp_options(snippets: bool = true, include_declaration: bool = true, highlight: bool = false,
               display_messages: bool = true, display_progress: bool = false, hint_limit: i64 = 0) {
    // A running server keeps what it was told when it was initialized.
    lsp::snippets_enabled = snippets;
    preferences.declarations = include_declaration;
    if highlight != preferences.highlights {
        preferences.highlights = highlight;
        let at = view_cursor(foreground, viewpoint.view);
        if highlight && at >= 0 { view_cursors[at].highlight = true; }
        if !highlight { clear_highlights(); }
    }
    preferences.messages = display_messages;
    preferences.progress = display_progress;
    if preferences.inlay_limit != hint_limit {
        preferences.inlay_limit = clamp(hint_limit, 0, 255);
        reset_inlays();
    }
}

fn color_options(enabled: bool) {
    if preferences.colors == enabled { return; }
    preferences.colors = enabled;
    if !enabled { colors.clear(); }
    for c in connections { refresh_colors(c.client, c.wire); }
    event::request_redraw(redraw);
}

// lsp.enable decides if servers start. Those that run keep running.
fn set_enabled(enable: bool, display_hints: bool = false) {
    preferences.servers = enable;
    if preferences.inlay_hints == display_hints { return; }
    preferences.inlay_hints = display_hints;
    reset_inlays();
    if !preferences.inlay_hints { inlay_windows.clear(); }
}

fn closed(file: const u8[:], revoke: bool = false) {
    cancel_saves(file);
    let index = document_index(file);
    if index < 0 { return; }
    discard_notices(index);
    var count = 0;
    for win in inlay_windows {
        if win.document == index { discard_inlay(win); continue; }
        inlay_windows[count] = win;
        count++;
    }
    inlay_windows.pop_n(inlay_windows.len - count);
    if revoke && documents[index].git.trusted { ensure_git(index, "", false, true); }
    detach_document(index, revoke);
}

fn policy_changed(index: i64, local: bool, servers: bool) -> bool {
    index >= 0 && (documents[index].local != local || documents[index].servers != servers)
}

// The servers of an open document stay when the working directory changes.
fn change_directory(index: i64, cwd: const u8[:]) {
    if index >= 0 { replace_bytes(documents[index].cwd, cwd); }
}

// Called when an editor buffer is opened or edited without changing focus,
// including unsaved edits returned by workspace/applyEdit.
fn sync_hidden(file: const u8[:], text: const u8[:], language: const u8[:], cwd: const u8[:],
               encoding_name: const u8[:] = "", local: bool = false, servers: bool = true, owner: i64 = -1,
               number: i64 = -1) {
    if file.len == 0 {
        if owner < 0 || owner == scratch_owner() { return; }
        let existing = scratch_index(owner);
        let id = open_scratch(owner, language, cwd, local, revision());
        if !bytes::same(stored(documents[id].text), text) {
            if !store_snapshot(id, text, unix::document_limit(), existing >= 0) { release_document(id); }
            else { documents[id].version = revision(); }
        }
        return;
    }
    var index = document_index(file);
    if index >= 0 && index == foreground { return; }
    if policy_changed(index, local, servers) {
        closed(file, true);
        index = -1;
    }
    change_directory(index, cwd);
    if index < 0 {
        var user = toml::Tree {};
        lsp::language_config(cwd, file, local, user);
        let scratch = scratch_index(owner);
        index = new_document(file, cwd, language, user, revision(), local, servers, scratch);
        documents[index].number = if number < 0 { documents[index].version } else { number };
        if !store_snapshot(index, text, unix::document_limit(), scratch >= 0) { closed(file); return; }
        ensure_git(index, encoding_name, local);
        bind_document(index, user);
        restore_diagnostics(index, text);
        return;
    }
    ensure_git(index, encoding_name, local);
    let doc = documents[index];
    if !bytes::same(stored(doc.text), text) || (number >= 0 && number != doc.number) {
        vcs::update_document(documents[index].git.diff, rpc::now(), false);
        map_document_diagnostics(file, stored(doc.text), text);
        let version = revision();
        documents[index].number = if number < 0 { version } else { number };
        let change = lsp::single_change(stored(doc.text), text);
        let removed = stored(doc.text)[change.start..change.end];
        for c in connections {
            if !associated(doc, c.client.id) || !c.client.initialized { continue; }
            let _ = lsp::notify_change(c.client, c.wire, stored(doc.uri), text, documents[index].number, version,
                                     [change], removed);
            schedule_pull(c.client, c.wire, index, 250, true);
            schedule_details(c.client, c.wire, index, 250);
        }
        if !store_snapshot(index, text, unix::document_limit(), true) { closed(file); return; }
        documents[index].version = version;
    }
    if reconfiguring || stored(documents[index].language) != language { change_language(index, language, text); }
}

// The terminal calls this before it handles input. The same work after an
// edit would need a copy of the old text.
fn before_input() {
    if awaiting_completion() { let _ = hold_positions(); }
    if annotated(buffer.path) { let _ = snapshot_rows(); }
}

// With LIVE, the text is the editor's own and TEXT is not used.
fn sync(file: const u8[:], given: const u8[:], language: const u8[:], cwd: const u8[:],
        encoding_name: const u8[:] = "", editor_revision: i64 = -1, owner: i64 = -1, number: i64 = -1, live: bool = false) {
    defer { buffer.annotated = annotated(buffer.path); }
    if cwd != buffer.cwd {
        buffer.cwd.clear();
        buffer.cwd.append(cwd);
        change_directory(foreground, cwd);
    }
    let revoked = file == buffer.path && policy_changed(foreground, trusted.files, trusted.servers);
    let switched = revoked || buffer.version == 0 || file != buffer.path || language != buffer.language ||
                     (foreground < 0 && file.len > 0) ||
                     (file.len == 0 && owner != scratch_owner());
    if switched && (word_document() < 0 || (file.len == 0 && owner < 0)) { stop_word_index(); publish_words(-1); }
    if !switched {
        ensure_git(foreground, encoding_name, trusted.files);
        if reconfiguring && foreground >= 0 { change_language(foreground, language, snapshot_text()); }
    }
    // An edit that leaves the text alone still counts for the servers.
    let counted = !switched && foreground >= 0 && number >= 0 && number != documents[foreground].number;
    if !switched && !counted && (if live { live_unchanged() } else { unchanged(given) }) {
        buffer.editor_revision = editor_revision;
        take_text(given, live);
        return;
    }
    if !switched { begin_transaction(false); }
    // Usually the changes alone say enough.
    let whole = switched || exact_changes().len == 0 || snippet::running(active) ||
                (annotated(buffer.path) && steps.list.len == 0);
    let text = if live && whole { hx::live_text() } else { given };
    var mapped = false;
    if switched {
        cancel_signature();
        // Revoke first, before suspend_current could flush a debounced edit.
        if revoked { closed(file, true); }
        if !suspend_current() {
            if active_scratch >= 0 { release_document(active_scratch); }
            else { closed(buffer.path); }
        }
        begin_transaction(true);
        let index = document_index(file);
        let policy = policy_changed(index, trusted.files, trusted.servers);
        if policy { closed(file, true); } else { change_directory(index, cwd); }
    } else {
        if exact_changes().len == 0 && incremental() { compare_texts(buffer.version, snapshot_text(), text); }
        if tracks_words(word_document()) { track_edit(word_document(), text); }
        if annotated(buffer.path) {
            if steps.list.len > 0 { mapped = map_steps(buffer.path); }
            else {
                // Only comparing the texts needs the old one.
                let old = if exact_changes().len > 0 { "" } else { snapshot_text() };
                mapped = map_diagnostic_bytes(buffer.path, old, text, exact_changes());
            }
        }
    }
    let keep = !switched && completion_edit.ranges.len > 0 && completion_request.version == buffer.version;
    if !keep { cancel_completion(); }
    if !keep { discard_group(lsp::Method.Completion); }
    let rows = if mapped { lsp::indexed_lines(snapshot_rows()) } else { 0 };
    update_buffer(file, text, language, cwd, switched, exact_changes(), editor_revision, live);
    if mapped {
        let doc = lsp::Document { snapshot_text(), snapshot_rows(), lsp::OffsetEncoding.Utf8 };
        place_diagnostics(file, doc, exact_changes(), rows);
    }
    if keep { continue_completion(); }
    delta.to = buffer.version;
    if switched {
        if file.len > 0 {
            var user = toml::Tree {};
            foreground = document_index(file);
            let fresh = foreground < 0;
            if fresh {
                lsp::language_config(cwd, file, trusted.files, user);
                let scratch = scratch_index(owner);
                foreground = new_document(file, cwd, language, user, buffer.version, trusted.files, trusted.servers, scratch);
                if scratch >= 0 && !bytes::same(stored(documents[scratch].text), text) {
                    track_words(scratch, stored(documents[scratch].text), text);
                }
            } else {
                let doc = documents[foreground];
                if (number < 0 || number == doc.number) && bytes::same(stored(doc.text), text) { buffer.version = doc.version; }
                else {
                    track_words(foreground, stored(doc.text), text);
                    map_document_diagnostics(file, stored(doc.text), text);
                }
            }
            documents[foreground].number = if number < 0 { buffer.version } else { number };
            ensure_git(foreground, encoding_name, trusted.files);
            if fresh { bind_document(foreground, user); restore_diagnostics(foreground, text); }
            else {
                focus_providers(foreground);
                if reconfiguring || stored(documents[foreground].language) != language {
                    change_language(foreground, language, text);
                }
            }
            release_bytes(documents[foreground].text);
            documents[foreground].text = TextSpan {};
        } else if owner >= 0 {
            let existing = scratch_index(owner);
            active_scratch = open_scratch(owner, language, cwd, trusted.files, buffer.version);
            let snapshot = documents[active_scratch].text;
            if existing >= 0 && !bytes::same(stored(snapshot), text) { track_words(active_scratch, stored(snapshot), text); }
            release_bytes(snapshot);
            documents[active_scratch].text = TextSpan {};
        }
    }
    if active_scratch >= 0 { documents[active_scratch].version = buffer.version; }
    let edited = foreground >= 0 && documents[foreground].version != buffer.version;
    if edited { vcs::update_document(active_diff(), rpc::now(), false); }
    if foreground >= 0 {
        documents[foreground].version = buffer.version;
        documents[foreground].number = if number < 0 { buffer.version } else { number };
    }
    for c in connections {
        if !c.client.initialized { continue; }
        cancel_stale(c);
        if edited && c.client.focused {
            schedule_pull(c.client, c.wire, foreground, 250, true);
            schedule_details(c.client, c.wire, foreground, 250);
        }
        if switched || !c.client.focused { continue; }
        // The text of this version is at hand only now. Whole ones wait for
        // the end of a burst of edits.
        if c.client.sync == lsp::TextSync.Incremental { send_changes(c); }
        else { event::schedule(c.client.changed, rpc::now(), 0); }
    }
}

// :reload can change the Git commit or the document encoding even when
// the decoded text itself is unchanged. Notify registered LSP watchers too.
fn reload_git(file: const u8[:], encoding_name: const u8[:]) {
    if file.len == 0 { return; }
    file_event(file, lsp::FileChange.Changed);
    let index = document_index(file);
    if index < 0 { return; }
    ensure_git(index, encoding_name, if index == foreground { trusted.files } else { documents[index].git.trusted }, true);
}

fn stop() {
    cancel_completion();
    begin_transaction(true);
    cancel_saves();
    discard_notices();
    stop_git();
    view_cursors.clear();
    preferences.action_hints = false;
    cancel_symbol_query();
    stop_tags();
    reap_tags(true);
    begin_hover();
    clear_completion_cache();
    cancel_signature();
    clear_highlights();
    clear_groups();
    clear_links();
    reset_link_requests();
    // Queue every final message before waiting on any one child.
    // Debuggers and language servers share one write deadline and
    // process grace period. A peer can finish as soon as its pipe drains.
    var batch: rpc::Closing[>..] = [];
    dap::begin_shutdown(batch);
    let adapters = batch.len;
    while questions.len > 0 { answer_question(false); }
    queue_close(connections, "", batch);
    rpc::close_many(batch, if batch.len > adapters { 250 } else { 80 });
    dap::finish_shutdown();
    reset_servers();
    stop_word_index(true);
    path_work::cancel(true);
    publish_words();
    close_documents();
    stopped_servers.clear();
    inlay_windows.clear();
    lsp::remove_hints(hints, -1);
    colors.clear();
    dismiss();
}

fn command(command: Command, arg: const u8[:], cursor: i64, start: i64, end: i64) {
    let at = clamp(cursor, 0, buffer.length);
    let from = clamp(start, 0, buffer.length);
    let to = clamp(end, 0, buffer.length);
    match command {
        Goto g => { goto_place(g.place, at, from, to); },
        References => { ask_servers(lsp::Method.References, "No references found.", at, from, to); },
        SelectReferences => {
            ask_servers(lsp::Method.DocumentHighlight,
                        "No configured language server supports document-highlight", at, from, to);
        },
        Hover => { ask_servers(lsp::Method.Hover, "No configured language server supports hover", at, from, to); },
        SignatureHelp => {
            ask_servers(lsp::Method.SignatureHelp,
                        "No configured language server supports signature-help", at, from, to);
        },
        Complete c => { request_completion(at, from, to, c.auto); },
        CodeAction => {
            ask_servers(lsp::Method.CodeAction,
                        "No configured language server supports code actions", at, from, to);
        },
        Format => {
            ask_servers(lsp::Method.Formatting,
                "'format': A formatter isn't available, and no language server provides formatting capabilities",
                at, from, to);
        },
        FormatSelection => {
            if buffer.ranges.len > 1 {
                status("format_selections only supports a single selection for now", event::Severity.Error);
            } else {
                ask_servers(lsp::Method.RangeFormatting,
                            "No configured language server supports range formatting", at, from, to);
            }
        },
        PrepareRename => {
            if !prepare_rename(at, from, to) {
                status("No configured language server supports symbol renaming", event::Severity.Error);
            }
        },
        Rename => { rename(arg, at, from, to); },
        Symbols s => { symbol_picker(s.workspace, s.from, at, from, to); },
        // A scratch buffer has no URI to look up.
        Diagnostics d => { if d.workspace || buffer.path.len > 0 { diagnostic_picker(d.workspace); } },
        GotoDiagnostic g => { goto_diagnostic(g.step, cursor); },
        YankDiagnostic => { yank_diagnostic(arg, start, end); },
        GotoChange g => { goto_change(g.step, cursor); },
        SelectChange => { select_changes(start, end); },
        ResetChange => { reset_change(start, end); },
        ChangedFiles => { changed_file_picker(); },
        GotoTabstop t => {
            if !tabstop(t.forward, cursor) { status("no snippet is currently active", event::Severity.Error); }
        },
        WorkspaceCommand => { workspace_commands(arg); },
        RestartServers => { restart_named_servers(arg); },
        StopServers => { stop_named_servers(arg); },
        Debug d => { dap::command(d.command, arg, cursor); },
    }
}

fn accept(index: i64, budget: hx::EditBudget = hx::EditBudget {}) {
    if index < 0 || index >= menu_count() { dismiss(); return; }
    let item = menu_item(index);
    // Other items name a place or an action in protocol terms, which are
    // resolved against the text they meet.
    if item.kind == ItemKind.Completion && menu.version >= 0 && menu.version != buffer.version { dismiss(); return; }
    var bytes: u8[>..] = [];
    bytes.append(completion_payload(item));
    dismiss();
    if !language_item(item, bytes, budget) { dap::accept(item, bytes); }
}

fn poll() -> bool {
    defer { buffer.annotated = annotated(buffer.path); }
    poll_git(false);
    dap::poll();
    send_prepared_command();
    poll_highlights();
    poll_action_hints();
    poll_symbols();
    if !busy() && menu.resolve_index >= 0 { poll_resolution(rpc::now()); }
    for c in connections { poll_connection(c); }
    poll_inlays();
    poll_links();
    resume_group();
    if !busy() && !holding_paths() { poll_local_completions(); }
    present()
}
