// Resolve user language-server overrides. Project-local programs are never
// started just because a repository contains a languages.toml file.
namespace lsp;

import os;
import stdx.path;
import loader.toml_tree;
import loader.toml_value;
import loader.toml_json;
import loader.language_services;
import loader.language_config;
import loader.language_snapshot;
import stdx.string_list;
import lsp.registry;
import lsp.lib;
import lsp.file_operations;
import platform.process;

root struct ServerConfig {
    program: u8[>..] = [],
    arguments: u8[>..] = [],
    name: u8[>..] = [],
    settings: u8[>..] = [],
    environment: u8[>..] = [],
    only: u8[>..] = [], excluded: u8[>..] = [],
    required_roots: u8[>..] = [], require_root: bool = false,
    timeout: i64 = 20,
}

// Services for hidden buffers and a restart may refer to another
// workspace. Always use that document's own path and trust decision.
fn language_config(cwd: const u8[:], file: const u8[:], trusted: bool, user: toml::Tree&) {
    user.entries.clear();
    user.data.clear();
    var err: u8[>..] = [];
    if !langconfig::service_config(user,cwd,file,trusted,err) || !langconfig::validate_servers(user,err) {
        // The editor reports invalid files during startup and reload. A
        // service must never see a partially parsed command or environment.
        user.entries.clear();
        user.data.clear();
    }
}

fn language_option(user: const toml::Tree&, lang: const u8[:], key: const u8[:]) -> i64 {
    toml::member(user,langconfig::profile(user,lang),key)
}

fn language_id(user: const toml::Tree&, lang: const u8[:]) -> const u8[:] {
    let id = language_option(user,lang,"language-id");
    if id >= 0 { toml::text(user,id) } else { language(lang).id }
}

fn provider_name(t: const toml::Tree&, id: i64) -> const u8[:] {
    if toml::is_table(t,id) { toml::text(t,id,"name") } else { toml::text(t,id) }
}

fn server_names(user: const toml::Tree&, lang: const u8[:], out: u8[>..]&) {
    let list = language_option(user,lang,"language-servers");
    if list < 0 { out.append(language(lang).servers); return; }
    var i = toml::first(user,list);
    while i >= 0 {
        if i != toml::first(user,list) { out.push(0); }
        string_list::escape(out,provider_name(user,i));
        i = user.entries[i].next;
    }
}

fn language_features(user: const toml::Tree&, lang: const u8[:], plan: ServerConfig&) {
    let list = language_option(user,lang,"language-servers");
    if list < 0 {
        let only, excluded = feature_filters(lang,plan.name);
        plan.only.append(only);
        plan.excluded.append(excluded);
        return;
    }
    var i = toml::first(user,list);
    while i >= 0 {
        if provider_name(user,i) == plan.name {
            let _ = toml::strings(user,toml::member(user,i,"only-features"),plan.only,0);
            let _ = toml::strings(user,toml::member(user,i,"except-features"),plan.excluded,0);
            return;
        }
        i = user.entries[i].next;
    }
}

fn workspace(user: const toml::Tree&, lang: const u8[:], file: const u8[:], cwd: const u8[:],
             out: u8[>..]&, root_dirs: const u8[:] = "") {
    let _ = workspace_info(user, lang, file, cwd, out, root_dirs);
}

fn workspace_paths(user: const toml::Tree&, lang: const u8[:], roots: u8[>..]&, configured: u8[>..]&,
                   root_dirs: const u8[:] = "") {
    if !string_list::read(user,language_option(user,lang,"roots"),roots) {
        let builtin = language(lang).roots;
        if builtin.len > 0 { roots.append(builtin); roots.push(0); }
    }
    if !string_list::read(user,language_option(user,lang,"workspace-lsp-roots"),configured) {
        configured.append(root_dirs);
    }
}

fn workspace_info(user: const toml::Tree&, lang: const u8[:], file: const u8[:], cwd: const u8[:],
                  out: u8[>..]&, root_dirs: const u8[:] = "") -> bool {
    var roots: u8[>..] = [];
    var configured: u8[>..] = [];
    workspace_paths(user,lang,roots,configured,root_dirs);
    find_workspace_info(file,cwd,roots,out,configured)
}

fn configure(t: const toml::Tree&, name: const u8[:], plan: ServerConfig&) {
    let id = langconfig::server(t,name);
    let builtin = server(name);
    let command = toml::field(t,id,"command",0);
    let args = toml::field(t,id,"args",1);
    let environment = toml::field(t,id,"environment",2);
    let settings = toml::field(t,id,"config",3);
    let timeout = toml::field(t,id,"timeout",4);
    let required = toml::field(t,id,"required-root-patterns",5);
    plan.name.append(name);
    // A non-table override replaces the entire server, e.g. a
    // positional configuration. No sibling fields survive that change.
    let inherit = !toml::is_array(t,id);
    if command >= 0 { plan.program.append(toml::text(t,command)); }
    else if inherit { plan.program.append(builtin.program); }
    if args >= 0 { let _ = string_list::read(t,args,plan.arguments); }
    else if inherit { plan.arguments.append(builtin.args); }
    if settings >= 0 { toml::write_json(t,settings,plan.settings); }
    else { plan.settings.append(if inherit { builtin.config } else { "null" }); }
    if timeout >= 0 { plan.timeout = toml::unsigned(t,timeout); }
    else if inherit { plan.timeout = builtin.timeout; }
    if required >= 0 {
        plan.require_root = true;
        let _ = string_list::read(t,required,plan.required_roots);
    }
    var i = toml::first(t,environment);
    while i >= 0 {
        let key = toml::name(t,i);
        if key.len > 0 && !contains(key,'=') {
            string_list::escape(plan.environment,key);
            plan.environment.push('=');
            string_list::add(plan.environment,toml::text(t,i));
        }
        i = t.entries[i].next;
    }
}

// Keep the configured seconds exact. A millisecond deadline plus the
// current clock must still fit a signed 64-bit timestamp.
fn timeout_ms(seconds: i64) -> i64 { min(seconds,0x000fffffffffffff)*1000 }

fn matches_roots(dir: const u8[:], roots: const u8[:]) -> bool {
    var entries: u8[>..] = [];
    var candidate: u8[>..] = [];
    for marker in split(roots, '\x00') {
        if marker.len == 0 || !string_list::usable(marker) { continue; }
        if find(marker, "*") >= 0 || find(marker, "?") >= 0 || find(marker,"{") >= 0 ||
           find(marker,"[") >= 0 || contains(marker,'\\') {
            if entries.len == 0 && !list_dir(dir, entries) { continue; }
            for entry in split(entries, '\n') {
                if entry.len > 0 && glob(marker, entry, false) { return true; }
            }
        } else {
            candidate.clear();
            path::join(dir, marker, candidate);
            if file_exists(candidate) || is_dir(candidate) { return true; }
        }
    }
    false
}

fn find_workspace(file: const u8[:], cwd: const u8[:], roots: const u8[:],
                  out: u8[>..]&, root_dirs: const u8[:] = "") {
    let _ = find_workspace_info(file, cwd, roots, out, root_dirs);
}

// find_lsp_workspace distinguishes the directory used to launch a process
// from the optional root URI sent to it. Files outside the workspace and
// projects without any markers leave the root choice to the server.
fn find_workspace_info(file: const u8[:], cwd: const u8[:], roots: const u8[:],
                       out: u8[>..]&, root_dirs: const u8[:] = "") -> bool {
    let dir = path::parent(file);
    var workspace: u8[>..] = [];
    path::workspace(dir, workspace);
    // A nested project has its own markers and permissions. When no such
    // marker exists keep the working directory as the search boundary for
    // its descendants, including markerless monorepos with explicit roots.
    if workspace == dir && dir != cwd && !matches_roots(dir, ".git\x00.jj\x00.svn\x00.hg\x00.helix") {
        var current: u8[>..] = [];
        path::workspace(cwd, current);
        if path::relative(dir, current).len < dir.len {
            workspace.clear();
            workspace.append(current);
        }
    }
    // A configured subworkspace stops the marker search before it reaches
    // the root of a monorepo. Prefer the outermost marker below that limit.
    var limit: u8[>..] = [];
    for root in split(root_dirs, '\x00') {
        if root.len == 0 || !string_list::usable(root) { continue; }
        var joined: u8[>..] = [];
        var normal: u8[>..] = [];
        path::join(workspace, root, joined);
        if path::canonicalize(joined, normal) && normal.len > limit.len &&
           (normal == dir || path::relative(dir, normal).len < dir.len) {
            limit.clear();
            limit.append(normal);
        }
    }
    var top = dir;
    var found = false;
    var path = dir;
    loop {
        if matches_roots(path, roots) { top = path; found = true; }
        if path == limit || path == workspace || path == "." || path == "/" { break; }
        path = path::parent(path);
    }
    if found { out.append(top); return true; }
    out.append(workspace);
    limit.len > 0 || matches_roots(workspace, ".git\x00.jj\x00.svn\x00.hg\x00.helix")
}
