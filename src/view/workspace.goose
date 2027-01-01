// helix-view/src/document.rs::workspace_root. Retain the workspace of
// each path across :cd, including a scratch buffer's original workspace.
// Split views and files under the same root share the stored path.
namespace editor;
import view.editor;
import core.syntax;
import core.syntax.languages;
import loader.workspace_trust;
import loader.language_snapshot;
import dap.registry;
import lsp.registry;
import stdx.path;

struct Workspace {
    first: i64,
    past: i64,
    checked: bool = false,
    local: bool = false,
    servers: bool = false,
    stale: bool = false,
    restricted: bool = false,
    check_services: bool = false,
    prompted: bool = false,
}

fn remember_workspace(e: Editor&, file: const u8[:]) -> i64 {
    var root: u8[>..] = [];
    if file.len > 0 && file[0] == '/' { path::workspace(path::parent(file),root); }
    else { root.append(e.root); }
    for entry,id in e.workspaces {
        if e.workspace_names[entry.first..entry.past] == root { return id; }
    }
    let first = e.workspace_names.len;
    e.workspace_names.append(root);
    e.workspaces.push(Workspace { first: first, past: e.workspace_names.len, .. });
    e.workspaces.len-1
}

fn workspace_of(e: const Editor&, doc: i64) -> const u8[:] {
    if doc < 0 || e.docs[doc].workspace < 0 { return e.root[..]; }
    let entry = e.workspaces[e.docs[doc].workspace];
    e.workspace_names[entry.first..entry.past]
}

let STALE_WORKSPACE = "Workspace \x60.helix/\x60 config changed since \x60:workspace-trust\x60. Local config not loaded. Run \x60:workspace-trust\x60 to re-allow.";

// helix-loader/src/workspace_trust.rs::restricted_for_doc. The trust
// decision and service configuration share one lifetime per workspace.
fn workspace_status(e: Editor&, id: i64, state: trust::Status) {
    let entry = e.workspaces[id];
    let root = e.workspace_names[entry.first..entry.past];
    let local,servers = trust::allowed(e.config,root,state);
    let stale = state == trust::Status.Stale;
    let restricted = !local && state != trust::Status.Excluded && (stale || trust::local_config(root));
    e.workspaces[id].checked = true;
    e.workspaces[id].local = local;
    e.workspaces[id].servers = servers;
    e.workspaces[id].stale = stale;
    e.workspaces[id].restricted = restricted;
    e.workspaces[id].check_services = !servers && state == trust::Status.Untrusted;
}

fn invalidate_workspaces(e: Editor&) {
    for &entry in e.workspaces { entry.checked = false; }
}

fn configure_workspaces(e: Editor&, state: trust::Status, languages: const u8[:] = "") {
    invalidate_workspaces(e);
    langconfig::clear_projects();
    if e.local_trust { langconfig::remember_project(e.root,languages); }
    let id = remember_workspace(e,"");
    workspace_status(e,id,state);
    e.workspace_events = !e.headless;
}

// ConfigEvent::Update applies the new trust policy to the current
// workspace as well as other open documents. Do not reload the TOML
// here, since that would also undo the user's in-session changes.
fn refresh_workspace_policy(e: Editor&) {
    var project = trust::Files { want_languages:true, .. };
    let state = trust::snapshot_status(e.root,project);
    let local,servers = trust::allowed(e.config,e.root,state);
    var err: u8[>..] = [];
    e.local_trust = local && (state == trust::Status.Trusted || trust::read_implicit(e.root,project,err));
    e.server_trust = servers;
    configure_workspaces(e,state,project.languages);
    e.config_changed = true;
    e.languages_changed = true;
}

fn document_workspace(e: Editor&, doc: i64) -> Workspace {
    workspace_entry(e,e.docs[doc].workspace)
}

fn workspace_entry(e: Editor&, id: i64) -> Workspace {
    if id < 0 { return Workspace { .. }; }
    if !e.workspaces[id].checked {
        var project = trust::Files { want_languages:true, .. };
        let entry = e.workspaces[id];
        let root = e.workspace_names[entry.first..entry.past];
        let state = trust::snapshot_status(root,project);
        workspace_status(e,id,state);
        if e.workspaces[id].local {
            var err: u8[>..] = [];
            if state == trust::Status.Trusted || trust::read_implicit(root,project,err) {
                langconfig::remember_project(root,project.languages);
            } else { e.workspaces[id].local = false; }
        }
    }
    e.workspaces[id]
}

fn servers_to_load(language: i64) -> bool {
    if language < 0 { return false; }
    let servers,debugger = syntax::configured_services(language);
    if debugger || servers > 0 { return true; }
    let name = syntax::language_name(language);
    if servers < 0 && lsp::language(name).servers.len > 0 { return true; }
    dap::adapter(name).name.len > 0
}

fn restricted_for_doc(e: Editor&, doc: i64) -> bool {
    if !e.workspace_events || doc < 0 { return false; }
    let entry = document_workspace(e,doc);
    entry.restricted || (entry.check_services && servers_to_load(e.docs[doc].language))
}

// helix-term/src/handlers/workspace_trust.rs::DocumentDidOpen. A
// dismissal suppresses further prompts for this workspace only. Keep
// the target on the prompt, since another file may already have focus.
fn workspace_opened(e: Editor&, doc: i64) {
    if !e.workspace_events { return; }
    let entry = document_workspace(e,doc);
    if entry.stale {
        message(e,STALE_WORKSPACE);
        return;
    }
    if entry.prompted || !e.config.trust_prompt || !restricted_for_doc(e,doc) { return; }
    let id = e.docs[doc].workspace;
    e.workspaces[id].prompted = true;
    e.prompt_workspace = id;
    e.trust_selection = 0;
    e.ask_trust = true;
}
