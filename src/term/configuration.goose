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
import loader.toml_tree;
import stdx.path;
import view.editor;
import view.workspace;
import view.document;
import term.config;
import term.config.load;
import term.settings;
import view.theme;

fn load_settings(c: Config&, file: const u8[:], src: u8[>..]&, err: u8[>..]&,
                 local: bool = false, user: const u8[:] = "") -> bool {
    if !file_exists(file) { return true; }
    if !read_file(file,src) { format(err,"Failed to read ",file); return false; }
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
        var c = Config {};
        config::paths(c,e.config.config_file,e.config.log_file);
        config::install(e.config,c);
        var empty = syntax::Profiles {};
        apply_profiles(e,empty,c.editor_config);
        e.server_trust = false;
    }
    fail(e,err);
    false
}

fn configure(e: Editor&, prompt: bool, reload: bool = false) -> bool {
    hxlog::record(hxlog::DEBUG,"helix_term::config","Loading ",e.config.config_file);
    var c = Config {};
    var err: u8[>..] = [];
    config::paths(c,e.config.config_file,e.config.log_file);
    config::terminal_defaults(c);
    c.view.cell_width = e.config.view.cell_width;
    c.view.cell_height = e.config.view.cell_height;
    let state = trust::status(e.root);
    // Keep a working session on a bad reload unless its trust was revoked.
    var settings: u8[>..] = [];
    var config_file: u8[>..] = [];
    config_file.append(c.config_file);
    if reload {
        // Startup can use defaults without a config. A refresh reports
        // the missing file and leaves the working configuration intact.
        let meta,status = path::metadata_result(config_file);
        if status < 0 || path::directory(meta) {
            err.append("Failed to load config: ");
            path::os_error(err,if status < 0 { status } else { -21 });
            return invalid_config(e,err,!e.local_trust || state == trust::Status.Trusted);
        }
    }
    if !load_settings(c,config_file,settings,err) {
        return invalid_config(e,err,reload && (!e.local_trust || state == trust::Status.Trusted));
    }
    let local,servers = trust::allowed(c,e.root,state);
    let preserve = reload && e.local_trust == local && e.server_trust == servers;
    e.trust_stale = state == trust::Status.Stale;
    e.restricted = !local && state != trust::Status.Excluded &&
                   (!servers || e.trust_stale || trust::local_config(e.root));
    e.ask_trust = prompt && c.trust_prompt && e.restricted && !e.trust_stale;
    if e.ask_trust {
        for root in split(e.trust_prompted,0) { if e.root == root { e.ask_trust = false; break; } }
        if e.ask_trust {
            e.trust_selection = 0;
            e.trust_prompted.append(e.root);
            e.trust_prompted.push(0);
        }
    }
    e.local_trust = local;
    e.server_trust = servers;
    if local {
        var file: u8[>..] = [];
        path::join(e.root,".helix/config.toml",file);
        var workspace: u8[>..] = [];
        if !load_settings(c,file,workspace,err,true,settings) { return invalid_config(e,err,preserve); }
    }
    var languages = toml::Tree {};
    var profiles = syntax::Profiles {};
    if !langconfig::read(languages,e.cwd,"",local,err) || !syntax::load_profiles(profiles,languages,err) {
        return invalid_config(e,err,preserve);
    }
    // Application::refresh_config re-detects document properties before
    // publishing the new global enable flag. Pair maps use the new config.
    let read_editor_config = if reload { e.config.editor_config } else { c.editor_config };
    config::install(e.config,c);
    clear_status(e);
    apply_profiles(e,profiles,read_editor_config);
    // The terminal chooses the adaptive variant and handles the fallback
    // after probing color support. Only an explicit :theme should fail.
    if e.headless {
        var theme = tui::Theme {};
        if !tui::load_theme(theme,c.theme) {
            hxlog::record(hxlog::WARN,"helix_term::application","Failed to load theme ",c.theme);
            e.config.theme.clear();
            e.config.theme.append("default");
        }
    }
    if e.trust_stale && !local {
        message(e,"Workspace \x60.helix/\x60 config changed since \x60:workspace-trust\x60. Local config not loaded. Run \x60:workspace-trust\x60 to re-allow.");
    }
    return !e.error;
}

fn refresh_config(e: Editor&) {
    if configure(e,false,true) && e.status.len == 0 { message(e,"Config refreshed"); }
}

fn workspace_command(e: Editor&, cmd: const u8[:], prompt: bool = false) {
    e.ask_trust = false;
    let root = if prompt { e.root[..] } else { workspace_of(e,e.doc) };
    if !trust::change(root,cmd) { fail(e,"Could not update workspace trust"); return; }
    if !configure(e,false) { return; }
    if cmd == "workspace-trust" { message(e,"Workspace trusted"); }
    else if cmd == "workspace-untrust" { message(e,"Workspace trust revoked"); }
    else { message(e,"Workspace excluded"); }
}
