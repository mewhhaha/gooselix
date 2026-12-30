// helix-term/src/config.rs -- user and workspace settings.
namespace editor;
import term.logging;
import os;
import core.line_ending;
import core.syntax;
import core.syntax.languages;
import core.syntax.transport;
import core.syntax.tree_sitter;
import loader.editorconfig;
import loader.workspace_trust;
import loader.language_config;
import loader.language_snapshot;
import loader.toml_tree;
import stdx.path;
import stdx.fs;
import view.editor;
import view.workspace;
import view.document;
import term.config;
import term.config.load;
import term.settings;
import view.theme;

fn load_settings(c: Config&, file: const u8[:], src: const u8[:], err: u8[>..]&,
                 local: bool = false, user: const u8[:] = "") -> bool {
    var message: u8[>..] = [];
    let ok = if local { config::load_workspace(c,user,src,message) } else { config::load(c,src,message) };
    if !ok {
        format(err,"Error loading ",file,": ",message);
        return false;
    }
    return true;
}

fn apply_profiles(e: Editor&, profiles: const syntax::Profiles&, editor_config: bool) {
    syntax::install_profiles(profiles);
    ts::shutdown();
    hx::invalidate_lines();
    for &doc,i in e.docs {
        if !doc.active { continue; }
        // Refresh re-detects the language on every named document,
        // including one changed with :lang. Unlike :lang itself it
        // does not re-detect indentation or the current line ending.
        let text = if i == e.doc { active_text(e)[..] } else { stored_text(doc) };
        let id = if doc.path.len == 0 { -1 } else { syntax::detect(doc.path,text) };
        if editor_config && doc.path.len > 0 { doc.editor_config = ec::lookup(doc.path); }
        set_language(doc,id);
    }
    if e.doc >= 0 {
        ts::activate(syntax::language_name(e.docs[e.doc].language));
        hx::index_lines(active_text(e),e.docs[e.doc].revision);
        refresh_pairs(e);
    }
    e.config_changed = true;
    e.redraw = true;
}

fn invalid_config(e: Editor&, err: const u8[:], preserve: bool) -> bool {
    // A formerly trusted project's commands must not follow the user
    // across a directory change or a revocation if the new files fail.
    if !preserve {
        e.local_trust = false;
        e.project_profiles = false;
        e.project_settings = false;
        e.user_settings.clear();
        var c = Config {};
        config::copy_paths(c,e.config);
        config::install(e.config,c);
        var user = toml::Tree {};
        langconfig::publish(user);
        langconfig::clear_projects();
        invalidate_workspaces(e);
        var empty = syntax::Profiles {};
        apply_profiles(e,empty,c.editor_config);
        e.server_trust = false;
    }
    fail(e,err);
    false
}

// Editor::set_cwd preserves runtime changes, language selections, and
// the active theme. Only undo overlays supplied by the previous project.
// In particular, :cd must not treat a relative --config name in the new
// directory as the user's settings.
fn change_workspace(e: Editor&) -> bool {
    var err: u8[>..] = [];
    if e.project_settings {
        var c = Config {};
        base_settings(e,c);
        if !load_settings(c,e.config.config_file,e.user_settings,err) {
            return invalid_config(e,err,false);
        }
        config::install(e.config,c);
        e.user_settings.clear();
        e.project_settings = false;
        validate_theme(e);
        if e.doc >= 0 { refresh_pairs(e); }
        invalidate_workspaces(e);
        langconfig::clear_projects();
    }
    if e.project_profiles {
        var profiles = syntax::Profiles {};
        if !syntax::load_profiles(profiles,langconfig::user_snapshot,err) {
            return invalid_config(e,err,false);
        }
        e.project_profiles = false;
        apply_profiles(e,profiles,e.config.editor_config);
    }
    let id = remember_workspace(e,"");
    let entry = workspace_entry(e,id);
    e.local_trust = entry.local;
    e.server_trust = entry.servers;
    if entry.stale && !entry.local && (e.doc < 0 || workspace_of(e,e.doc) == e.root) {
        message(e,STALE_WORKSPACE);
    }
    true
}

fn base_settings(e: const Editor&, c: Config&) {
    config::copy_paths(c,e.config);
    config::terminal_defaults(c);
    c.view.cell_width = e.config.view.cell_width;
    c.view.cell_height = e.config.view.cell_height;
}

fn validate_theme(e: Editor&) {
    // The terminal chooses the adaptive variant and handles the fallback
    // after probing color support. Only an explicit :theme should fail.
    if e.headless {
        var theme = tui::Theme {};
        if !tui::load_theme(theme,e.config.theme) {
            hxlog::record(hxlog::WARN,"helix_term::application","Failed to load theme ",e.config.theme);
            e.config.theme.clear();
            e.config.theme.append("default");
        }
    }
}

fn configure(e: Editor&, reload: bool = false) -> bool {
    hxlog::record(hxlog::DEBUG,"helix_term::config","Loading ",e.config.config_file);
    var c = Config {};
    var err: u8[>..] = [];
    base_settings(e,c);
    // Keep a working session on a bad reload unless its trust was revoked.
    var settings: u8[>..] = [];
    var config_file: u8[>..] = [];
    config_file.append(c.config_file);
    // Config::load_default reads the global file first. A missing file
    // selects defaults even for a trusted project with a local keymap.
    // The language loader below has its own startup path.
    let meta,status = path::metadata_result(config_file);
    let global = meta.exists;
    var project = trust::Files { want_config:global, want_languages:true, .. };
    let state = trust::snapshot_status(e.root,project);
    if reload {
        // Startup can use defaults without a config. A refresh reports
        // the missing file and leaves the working configuration intact.
        if status < 0 || path::directory(meta) {
            err.append("Failed to load config: ");
            path::os_error(err,if status < 0 { status } else { -21 });
            return invalid_config(e,err,!e.local_trust || state == trust::Status.Trusted);
        }
    }
    if global && (!path::regular(meta) || !disk::read(config_file,meta,settings)) {
        format(err,"Failed to read ",config_file);
        return invalid_config(e,err,reload && (!e.local_trust || state == trust::Status.Trusted));
    }
    if global && !load_settings(c,config_file,settings,err) {
        return invalid_config(e,err,reload && (!e.local_trust || state == trust::Status.Trusted));
    }
    let local,servers = trust::allowed(c,e.root,state);
    let preserve = reload && e.local_trust == local && e.server_trust == servers;
    e.local_trust = local;
    e.server_trust = servers;
    if local && state != trust::Status.Trusted && !trust::read_implicit(e.root,project,err) {
        return invalid_config(e,err,preserve);
    }
    if project.config.len > 0 {
        var file: u8[>..] = [];
        path::join(e.root,".helix/config.toml",file);
        if !load_settings(c,file,project.config,err,true,settings) { return invalid_config(e,err,preserve); }
    }
    var user = toml::Tree {};
    if !langconfig::read(user,e.cwd,"",false,err) {
        return invalid_config(e,err,preserve);
    }
    var languages = toml::Tree {};
    langconfig::copy_tree(languages,user);
    var profiles = syntax::Profiles {};
    if (project.languages.len > 0 && !langconfig::add(languages,project.languages,err)) ||
       !syntax::load_profiles(profiles,languages,err) {
        return invalid_config(e,err,preserve);
    }
    // Application::refresh_config re-detects document properties before
    // publishing the new global enable flag. Pair maps use the new config.
    let read_editor_config = if reload { e.config.editor_config } else { c.editor_config };
    config::install(e.config,c);
    e.project_settings = project.config.len > 0;
    e.project_profiles = project.languages.len > 0;
    e.user_settings.clear();
    if e.project_settings { e.user_settings.append(settings); }
    langconfig::publish(user);
    clear_status(e);
    apply_profiles(e,profiles,read_editor_config);
    validate_theme(e);
    configure_workspaces(e,state,project.languages);
    if state == trust::Status.Stale && !local && (e.doc < 0 || workspace_of(e,e.doc) == e.root) {
        message(e,STALE_WORKSPACE);
    }
    return !e.error;
}

fn refresh_config(e: Editor&) {
    if configure(e,true) && e.status.len == 0 { message(e,"Config refreshed"); }
}

fn workspace_command(e: Editor&, cmd: const u8[:], prompt: bool = false) {
    e.ask_trust = false;
    let root = if prompt && e.prompt_workspace >= 0 {
        let entry = e.workspaces[e.prompt_workspace];
        e.workspace_names[entry.first..entry.past]
    } else { workspace_of(e,e.doc) };
    if !trust::change(root,cmd) { fail(e,"Could not update workspace trust"); return; }
    if !configure(e,true) {
        // The trust record changed even when the configuration refresh
        // failed. Redraw all affected badges and apply revocations without
        // granting new project settings from an unsuccessful refresh.
        let state = trust::status(e.root);
        let local,servers = trust::allowed(e.config,e.root,state);
        e.local_trust = e.local_trust && local;
        e.server_trust = e.server_trust && servers;
        configure_workspaces(e,state);
        e.config_changed = true;
        e.redraw = true;
        return;
    }
    if e.status.len == 0 { message(e,"Config refreshed"); }
}
