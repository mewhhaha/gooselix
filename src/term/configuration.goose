// helix-term/src/config.rs -- user and workspace settings.
namespace editor;
import os;
import loader.workspace_trust;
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

fn configure(e: Editor&, prompt: bool) -> bool {
    var c = Config {};
    var err: u8[>..] = [];
    config::paths(c,e.config.config_file,e.config.log_file);
    if !load_settings(c,c.config_file,err) { fail(e,err); return false; }
    let state = trust::status(e.root);
    let local,servers = trust::allowed(c,e.root,state);
    e.ask_trust = prompt && c.trust_prompt && !local && state != trust::Status.Excluded &&
                  (!servers || trust::local_config(e.root));
    e.trust_stale = state == trust::Status.Stale;
    e.local_trust = local;
    e.server_trust = servers;
    if local {
        var file: u8[>..] = [];
        path::join(e.root,".helix/config.toml",file);
        if !load_settings(c,file,err) { fail(e,err); return false; }
    }
    config::install(e.config,c);
    set_theme(e,c.theme);
    if e.error {
        e.config.theme.clear();
        e.config.theme.append("default");
    }
    if e.doc >= 0 { refresh_pairs(e); }
    e.config_changed = true;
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
