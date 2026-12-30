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
import lsp.config;
import platform.process;
import stdx.path;
import view.editor;
import view.document;
import term.config;
import term.settings;
import term.commands.typed;

fn load_settings(c: Config&, file: const u8[:], err: u8[>..]&) -> bool {
    if !file_exists(file) { return true; }
    var src: u8[>..] = [];
    if !read_file(file,src) { format(err,"Failed to read ",file); return false; }
    var message: u8[>..] = [];
    if !config::load(c,src,message) {
        format(err,"Error loading ",file,": ",message);
        return false;
    }
    return true;
}

fn apply_profiles(e: Editor&, profiles: const syntax::Profiles&) {
    syntax::install_profiles(profiles);
    ts::shutdown();
    hx::invalidate_lines();
    for &doc,i in e.docs {
        if !doc.active { continue; }
        let manual = doc.manual_language;
        let text = if i == e.doc { e.text[..] } else { stored_text(doc) };
        let id = syntax::language_id(manual);
        if manual.len > 0 && (id >= 0 || manual == "text" || manual == "plaintext") {
            set_language(doc,id);
            doc.manual_language = manual;
        } else {
            let crlf = doc.crlf;
            detect(doc,text);
            doc.crlf = crlf;
        }
        if e.config.editor_config {
            let encoding = doc.encoding;
            ec::apply(doc);
            doc.encoding = encoding;
        }
    }
    if e.doc >= 0 {
        ts::activate(syntax::language_name(e.docs[e.doc].language));
        hx::index_lines(e.text,e.docs[e.doc].revision);
        refresh_pairs(e);
    }
    e.syntax_stack.clear();
    e.config_changed = true;
    e.redraw = true;
}

fn invalid_config(e: Editor&, err: const u8[:]) -> bool {
    // A formerly trusted project's commands must not follow the user
    // across a directory change or a revocation if the new files fail.
    if !e.local_trust {
        var c = Config {};
        config::paths(c,e.config.config_file,e.config.log_file);
        config::install(e.config,c);
        var empty = syntax::Profiles {};
        apply_profiles(e,empty);
        e.server_trust = false;
    }
    fail(e,err);
    false
}

fn terminal_defaults(c: Config&) {
    var value: u8[>..] = [];
    var file: u8[>..] = [];
    if env("TMUX",value) && value.len > 0 && proc::which("tmux",file) {
        c.has_terminal = true;
        c.terminal_command.append("tmux");
        c.terminal_args.append("split-window");
        return;
    }
    value.clear();
    file.clear();
    if env("WEZTERM_UNIX_SOCKET",value) && value.len > 0 && proc::which("wezterm",file) {
        c.has_terminal = true;
        c.terminal_command.append("wezterm");
        c.terminal_args.append("cli\0split-pane");
    }
}

fn configure(e: Editor&, prompt: bool) -> bool {
    hxlog::record(hxlog::DEBUG,"helix_term::config","Loading ",e.config.config_file);
    var c = Config {};
    var err: u8[>..] = [];
    config::paths(c,e.config.config_file,e.config.log_file);
    terminal_defaults(c);
    if !load_settings(c,c.config_file,err) { e.local_trust = false; return invalid_config(e,err); }
    let state = trust::status(e.root);
    let local,servers = trust::allowed(c,e.root,state);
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
        if !load_settings(c,file,err) { e.local_trust = false; return invalid_config(e,err); }
    }
    var user: u8[>..] = [];
    lsp::language_config(e.cwd,"",local,user);
    var profiles = syntax::Profiles {};
    if !syntax::load_profiles(profiles,user,err) { e.local_trust = false; return invalid_config(e,err); }
    config::install(e.config,c);
    clear_status(e);
    apply_profiles(e,profiles);
    set_theme(e,c.theme);
    if e.error {
        e.config.theme.clear();
        e.config.theme.append("default");
    }
    if !e.error && e.trust_stale && !local {
        message(e,"Workspace \x60.helix/\x60 config changed since \x60:workspace-trust\x60. Local config not loaded. Run \x60:workspace-trust\x60 to re-allow.");
    }
    return !e.error;
}

fn workspace_command(e: Editor&, cmd: const u8[:]) {
    e.ask_trust = false;
    if !trust::change(e.root,cmd) { fail(e,"Could not update workspace trust"); return; }
    if !configure(e,false) { return; }
    if cmd == "workspace-trust" { message(e,"Workspace trusted"); }
    else if cmd == "workspace-untrust" { message(e,"Workspace trust revoked"); }
    else { message(e,"Workspace excluded"); }
}
