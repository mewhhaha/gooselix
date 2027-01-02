// Resolve user language-server overrides. Project-local programs are never
// started just because a repository contains a languages.toml file.
namespace lsp;

import os;
import stdx.path;
import loader.toml_tree;
import loader.toml_value;
import loader.toml_json;
import loader.language_schema;
import loader.language_config;
import loader.language_snapshot;
import stdx.string_list;
import stdx.token_list;
import lsp.registry;
import lsp.lib;
import loader.glob;
import stdx.remove;
import core.chars;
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
    if !langconfig::service_config(user, cwd, file, trusted, err) || !langconfig::validate(user, err) {
        // The editor reports invalid files during startup and reload. A
        // service must never see a partially parsed command or environment.
        user.entries.clear();
        user.data.clear();
    }
}

fn language_option(user: const toml::Tree&, lang: const u8[:], key: const u8[:]) -> i64 {
    toml::member(user, langconfig::profile(user, lang), key)
}

fn language_id(user: const toml::Tree&, lang: const u8[:]) -> const u8[:] {
    let id = language_option(user, lang, "language-id");
    if id >= 0 { return toml::text(user, id); }
    let builtin = language(lang).id;
    if builtin.len > 0 { builtin } else { lang }
}

fn provider_name(t: const toml::Tree&, id: i64) -> const u8[:] {
    if toml::is_table(t, id) { toml::text(t, id, "name") } else { toml::text(t, id) }
}

fn server_names(user: const toml::Tree&, lang: const u8[:], out: u8[>..]&) {
    let list = language_option(user, lang, "language-servers");
    if list < 0 {
        // Generated defaults contain only nonempty, NUL-free names.
        for name in split(language(lang).servers, 0) {
            if name.len > 0 { token_list::add(out, name); }
        }
        return;
    }
    var i = toml::first(user, list);
    while i >= 0 {
        token_list::add(out, provider_name(user, i));
        i = user.entries[i].next;
    }
}

fn language_features(user: const toml::Tree&, lang: const u8[:], plan: ServerConfig&) {
    let list = language_option(user, lang, "language-servers");
    if list < 0 {
        for filter in FILTERS {
            if filter.language != lang || filter.server != plan.name { continue; }
            plan.only.append(filter.only);
            plan.excluded.append(filter.excluded);
        }
        return;
    }
    var i = toml::first(user, list);
    while i >= 0 {
        if provider_name(user, i) == plan.name {
            let _ = toml::strings(user, toml::member(user, i, "only-features"), plan.only, 0);
            let _ = toml::strings(user, toml::member(user, i, "except-features"), plan.excluded, 0);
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
    if !string_list::read(user, language_option(user, lang, "roots"), roots) {
        let builtin = language(lang).roots;
        if builtin.len > 0 { roots.append(builtin); roots.push(0); }
    }
    if !string_list::read(user, language_option(user, lang, "workspace-lsp-roots"), configured) {
        configured.append(root_dirs);
    }
}

fn workspace_info(user: const toml::Tree&, lang: const u8[:], file: const u8[:], cwd: const u8[:],
                  out: u8[>..]&, root_dirs: const u8[:] = "") -> bool {
    var roots: u8[>..] = [];
    var configured: u8[>..] = [];
    workspace_paths(user, lang, roots, configured, root_dirs);
    find_workspace_info(file, cwd, roots, out, configured)
}

fn configure(t: const toml::Tree&, name: const u8[:], plan: ServerConfig&) {
    let id = langconfig::server(t, name);
    let builtin = server(name);
    let command = toml::field(t, id, "command", 0);
    let args = toml::field(t, id, "args", 1);
    let environment = toml::field(t, id, "environment", 2);
    let settings = toml::field(t, id, "config", 3);
    let timeout = toml::field(t, id, "timeout", 4);
    let required = toml::field(t, id, "required-root-patterns", 5);
    plan.name.append(name);
    // A non-table override replaces the entire server, e.g. a
    // positional configuration. No sibling fields survive that change.
    let inherit = !toml::is_array(t, id);
    if command >= 0 { plan.program.append(toml::text(t, command)); }
    else if inherit { plan.program.append(builtin.program); }
    if args >= 0 { let _ = string_list::read(t, args, plan.arguments); }
    else if inherit { plan.arguments.append(builtin.args); }
    if settings >= 0 { toml::write_json(t, settings, plan.settings); }
    else { plan.settings.append(if inherit { builtin.config } else { "null" }); }
    if timeout >= 0 { plan.timeout = toml::unsigned(t, timeout); }
    else if inherit { plan.timeout = builtin.timeout; }
    if required >= 0 {
        plan.require_root = true;
        let _ = string_list::read(t, required, plan.required_roots);
    }
    var i = toml::first(t, environment);
    while i >= 0 {
        let key = toml::name(t, i);
        if key.len > 0 && !contains(key, '=') {
            string_list::escape(plan.environment, key);
            plan.environment.push('=');
            string_list::add(plan.environment, toml::text(t, i));
        }
        i = t.entries[i].next;
    }
}

// Keep the configured seconds exact. A millisecond deadline plus the
// current clock must still fit a signed 64-bit timestamp.
fn timeout_ms(seconds: i64) -> i64 { min(seconds, 0x000fffffffffffff)*1000 }

// helix-core/src/syntax/config.rs::RootMarkers. Both root markers and
// required-root-patterns match immediate filenames with Glob::new.
fn compile_markers(roots: const u8[:], set: glob::Set&, codes: glob::Pattern[>..]&) {
    for marker in split(roots, 0) {
        if marker.len == 0 || !string_list::usable(marker) { continue; }
        let code, ok = glob::compile_set(set, marker, glob::Mode.Default);
        if ok { codes.push(code); }
    }
}

fn match_directory(dir: const u8[:], set: glob::Set&, codes: const glob::Pattern[:]) -> bool, bool {
    let meta = path::metadata(dir);
    if !path::directory(meta) { return false, false; }
    var candidate: u8[>..] = [];
    var wildcard = false;
    for code in codes {
        if code.fast != glob::Fast.Exact { wildcard = true; continue; }
        // A literal marker is a directory entry, even for a dangling
        // symlink. A slash or a dot component can never be an entry.
        let name = set.bytes[code.prefix..code.stop];
        if name.len == 0 || name == "." || name == ".." || contains(name, '/') { continue; }
        candidate.clear();
        path::join(dir, name, candidate);
        if path::metadata(candidate, false).exists { return true, true; }
    }
    if !wildcard { return false, true; }
    var target: u8[>..] = [];
    if !path::resolve_target(dir, target) { return false, false; }
    var matched = false;
    let ok = disk::every_entry(target, meta) { entry =>
        for code in codes {
            if code.fast != glob::Fast.Exact && glob::matches(set, code, entry) {
                matched = true;
                break;
            }
        }
        !matched
    };
    return matched, matched || ok;
}

fn matches_roots(dir: const u8[:], roots: const u8[:]) -> bool {
    var set = glob::Set {};
    var codes: glob::Pattern[>..] = [];
    compile_markers(roots, set, codes);
    let matched, _ = match_directory(dir, set, codes);
    matched
}

fn find_workspace(file: const u8[:], cwd: const u8[:], roots: const u8[:],
                  out: u8[>..]&, root_dirs: const u8[:] = "") {
    let _ = find_workspace_info(file, cwd, roots, out, root_dirs);
}

// helix-lsp/src/lib.rs::find_lsp_workspace. The process always receives
// a working directory. rootUri stays null for a file outside the editor
// workspace and when a markerless workspace has no matching roots.
fn find_workspace_info(file: const u8[:], cwd: const u8[:], roots: const u8[:],
                       out: u8[>..]&, root_dirs: const u8[:] = "") -> bool {
    var workspace: u8[>..] = [];
    let marked = path::workspace_info(cwd, workspace);
    let parent = path::parent(file);
    var full: u8[>..] = [];
    path::join(cwd, if hx::valid_utf8(parent) { parent } else { "." }, full);
    var dir: u8[>..] = [];
    if !path::canonicalize(full, dir) || !path::in_tree(dir, workspace) {
        out.append(workspace);
        return false;
    }
    // A configured subworkspace stops the search at the innermost
    // matching ancestor. If that subtree has no markers, Helix still
    // supplies the workspace as the root URI.
    // Keep every matching ancestor. If a parent does not exist yet
    // (for example a new document), the next readable limit still applies.
    var limits: i64[>..] = [];
    var offset = 0;
    while offset < root_dirs.len {
        let start = offset;
        while offset < root_dirs.len && root_dirs[offset] != 0 { offset++; }
        let root = root_dirs[start..offset];
        offset++;
        if !string_list::usable(root) { continue; }
        var joined: u8[>..] = [];
        var normal: u8[>..] = [];
        path::join(workspace, root, joined);
        if path::canonicalize(joined, normal) && path::in_tree(dir, normal) { limits.push(normal.len); }
    }
    var set = glob::Set {};
    var codes: glob::Pattern[>..] = [];
    compile_markers(roots, set, codes);
    var at: const u8[:] = dir[..];
    var top = 0;
    var manual = false;
    loop {
        let matched, readable = match_directory(at, set, codes);
        if matched { top = at.len; }
        if readable && contains(limits, at.len) { manual = true; break; }
        if at == workspace || at == "." || at == "/" { break; }
        at = path::parent(at);
    }
    if top > 0 { out.append(dir[..top]); return true; }
    out.append(workspace);
    marked || manual
}
