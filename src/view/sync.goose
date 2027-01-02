// Exchange snapshots at input and save boundaries. Only the current view
// has an editable array. Language servers retain the hidden documents too.
namespace editor;
import os;
import core.syntax;
import dap.terminal;
import dap.parameters;
import lsp.services;
import lsp.connections;
import lsp.state;
import lsp.completion;
import lsp.symbols;
import view.document;
import view.editor;
import view.workspace;
import vcs.service;

// helix-loader/src/workspace_trust.rs demote_for_query. A stale
// grant can keep language servers running, but it does not permit a
// debugger unless the implicit servers policy or a trusted glob allows it.
fn document_trust(e: Editor&, id: i64) -> bool, bool, bool {
    let root = workspace_of(e, id);
    var local = e.local_trust;
    var servers = e.server_trust;
    if root.len > 0 && root != e.root {
        let entry = document_workspace(e, id);
        local = entry.local;
        servers = entry.servers;
    }
    return local, servers, servers && (local || e.config.trust_level != TrustLevel.None);
}

fn moved(e: const Editor&, view: i64, doc: i64) -> bool {
    for m in e.moved { if m.view == view && m.doc == doc { return true; } }
    false
}

// Tell the services where each split's primary selection is.
fn place_cursors(e: Editor&) {
    svc::begin_cursors();
    for node, view in e.tree.nodes {
        if view == e.tree.focus || !tui::is_view(e.tree, view) { continue; }
        let state = state_index(e, view, node.doc);
        if state < 0 { continue; }
        let r = stored_ranges(e.views[state])[e.views[state].primary];
        let text = if node.doc == e.doc { hx::text_through(hx::live, r.head) } else { stored_text(e.docs[node.doc]) };
        let doc = svc::document_index(e.docs[node.doc].path);
        svc::place_cursor(doc, view, hx::cursor(text, r), hx::lo(r), hx::hi(r), false, moved(e, view, node.doc));
    }
    let r = e.ranges[e.primary];
    svc::focus(cursor(e), hx::lo(r), hx::hi(r), e.tree.focus, moved(e, e.tree.focus, e.doc));
    svc::end_cursors();
    e.moved.clear();
}

fn sync_services(e: Editor&) {
    if e.doc < 0 { return; }
    svc::trust_workspace(e.local_trust);
    for event in e.closed_paths { svc::closed(e.event_paths[event.first..event.end]); }
    e.closed_paths.clear();
    let doc = e.docs[e.doc];
    let hidden = e.hidden_changed || e.config_changed;
    if e.synced_doc != e.doc || e.synced_revision != doc.revision || hidden || e.saved_docs.len > 0 {
        if e.synced_doc != e.doc || e.config_changed || e.saved_docs.len > 0 {
            let local, servers, debug = document_trust(e, e.doc);
            svc::set_git_async(!e.headless);
            dap::allow_launch(debug);
            svc::trust(local, servers);
            svc::lsp_options(e.config.snippets, e.config.include_declaration, e.config.auto_highlight,
                             e.config.display_messages, e.config.display_progress, e.config.hint_limit);
            svc::color_options(e.config.view.color_swatches || e.config.view.color_values);
            svc::set_enabled(e.config.lsp, e.config.display_hints);
            if e.config_changed { svc::defer_inlays(e.config.idle_timeout); }
            svc::completion_options(e.config.completion_replace, e.config.preview_completion);
            svc::workspace_roots(e.config.workspace_roots);
            svc::set_completion(e.config.word_completion, e.config.path_completion, e.config.word_trigger, !e.headless);
            svc::syntax_settings(e.config);
            if e.config_changed { dap::terminal(e.config.terminal_command, e.config.terminal_args); }
            e.config_changed = false;
        }
        svc::reconfiguring = e.languages_changed;
        e.languages_changed = false;
        var language: u8[>..] = [];
        language.append(syntax::language_name(doc.language));
        if hidden {
            svc::prune_scratches() { id => id < e.docs.len && e.docs[id].active };
        }
        svc::sync(doc.path, "", language, e.cwd, doc.encoding, doc.revision, e.doc, doc.version, true);
        e.synced_doc = e.doc;
        e.synced_revision = doc.revision;
        var snapshot: u8[>..] = [];
        if hidden {
            for &d, id in e.docs {
                if id == e.doc || !d.active { continue; }
                language.clear();
                language.append(syntax::language_name(d.language));
                snapshot.clear();
                snapshot.append(stored_text(d));
                let local, servers, _ = document_trust(e, id);
                svc::sync_hidden(d.path, snapshot, language, e.cwd, d.encoding, local, servers, id, d.version);
            }
            e.hidden_changed = false;
        }
        svc::reconfiguring = false;
        // didSave is issued at completion against the original URI and
        // text. Notify filesystem watchers after processing any rename.
        for save in e.saved_docs {
            if e.docs[save.doc].active {
                svc::file_written(e.event_paths[save.first..save.end], save.created);
            }
        }
        e.saved_docs.clear();
        e.service_active = true;
    }
    e.event_paths.clear();
    svc::indentation(doc.tab_width, doc.indent > 0);
    svc::snippet_selection(e.ranges);
}
