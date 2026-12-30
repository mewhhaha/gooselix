// Exchange snapshots at input and save boundaries. Only the current view
// has an editable array. Language servers retain the hidden documents too.
namespace editor;
import os;
import core.syntax;
import dap.terminal;
import dap.parameters;
import loader.workspace_trust;
import lsp.services;
import lsp.connections;
import lsp.state;
import lsp.completion;
import lsp.symbols;
import view.document;
import view.editor;
import vcs.service;
import stdx.path;

// helix-loader/src/workspace_trust.rs demote_for_query. A stale
// grant can keep language servers running, but it does not permit a
// debugger unless the implicit servers policy or a trusted glob allows it.
fn document_trust(e: const Editor&, file: const u8[:]) -> bool, bool, bool {
    var root: u8[>..] = [];
    if file.len > 0 { path::workspace(path::parent(file),root); }
    var local = e.local_trust;
    var servers = e.server_trust;
    if root.len > 0 && root != e.root {
        let config,allowed = trust::allowed(e.config,root,trust::status(root));
        local = config;
        servers = allowed;
    }
    return local,servers,servers && (local || e.config.trust_level != 0);
}

fn sync_services(e: Editor&) {
    if e.doc < 0 { return; }
    for event in e.file_events {
        let old = e.event_paths[event.first..event.middle];
        let new = e.event_paths[event.middle..event.end];
        if event.deleted { svc::did_delete(old,event.directory); }
        else if old.len == 0 { svc::did_create(new,false,event.overwritten); }
        else {
            if new.len > 0 { svc::did_move(old,new,event.directory); }
            if !event.directory { svc::closed(old); }
        }
    }
    e.file_events.clear();
    e.event_paths.clear();
    let doc = e.docs[e.doc];
    let hidden = e.hidden_changed || e.config_changed;
    if e.synced_doc != e.doc || e.synced_revision != doc.revision || hidden || e.saved_docs.len > 0 {
        if e.synced_doc != e.doc || e.config_changed || e.saved_docs.len > 0 {
            let local,servers,debug = document_trust(e,doc.path);
            svc::set_git_async(!e.headless);
            dap::allow_launch(debug);
            svc::trust(local,servers);
            svc::lsp_options(e.config.snippets,e.config.include_declaration,e.config.auto_highlight,
                             e.config.display_messages,e.config.display_progress,e.config.hint_limit);
            svc::color_options(e.config.view.color_swatches || e.config.view.color_values);
            svc::set_enabled(e.config.lsp,e.config.display_hints);
            if e.config_changed { svc::defer_inlays(e.config.idle_timeout); }
            svc::completion_options(e.config.completion_replace,e.config.preview_completion);
            svc::workspace_roots(e.config.workspace_roots);
            svc::set_completion(e.config.word_completion,e.config.path_completion,e.config.word_trigger,!e.headless);
            svc::syntax_settings(e.config);
            if e.config_changed { dap::terminal(e.config.terminal_command,e.config.terminal_args); }
            e.config_changed = false;
        }
        var language: u8[>..] = [];
        language.append(syntax::language_name(doc.language));
        if hidden {
            svc::prune_scratches() { id => id < e.docs.len && e.docs[id].active };
        }
        svc::sync(doc.path,active_text(e),language,e.cwd,doc.encoding,doc.revision,e.doc);
        e.synced_doc = e.doc;
        e.synced_revision = doc.revision;
        var snapshot: u8[>..] = [];
        if hidden {
            for &d,id in e.docs {
                if id == e.doc || !d.active { continue; }
                language.clear();
                language.append(syntax::language_name(d.language));
                snapshot.clear();
                snapshot.append(stored_text(d));
                let local,servers,_ = document_trust(e,d.path);
                svc::sync_hidden(d.path,snapshot,language,e.cwd,d.encoding,local,servers,id);
            }
            e.hidden_changed = false;
        }
        // didSave is issued at completion against the original URI and
        // text. Notify filesystem watchers after processing any rename.
        for id in e.saved_docs {
            if e.docs[id].active { svc::file_written(e.docs[id].path); }
        }
        e.saved_docs.clear();
        e.service_active = true;
    }
    svc::indentation(doc.tab_width,doc.indent > 0);
    svc::snippet_selection(e.ranges);
}
