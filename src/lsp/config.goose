// Resolve user language-server overrides. Project-local programs are never
// started just because a repository contains a languages.toml file.
namespace lsp;

import os;
import stdx.path;
import loader.toml;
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

fn user_languages(out: u8[>..]&) {
    var config: u8[>..] = [];
    if !env("XDG_CONFIG_HOME", config) || config.len == 0 || config[0] != '/' {
        config.clear();
        if !env("HOME", config) || config.len == 0 || config[0] != '/' { return; }
        config.append("/.config");
    }
    for rel in ["helix/languages.toml", "gooselix/languages.toml"] {
        var file: u8[>..] = [];
        path::join(config, rel, file);
        if path::regular(path::metadata(file)) && read_file(file, out) { out.push('\n'); }
    }
}

// The trust decision belongs to this file's workspace, which can differ
// from the editor's working directory in a split or a picker preview.
fn project_config(cwd: const u8[:], file: const u8[:], out: u8[>..]&) {
    if cwd.len == 0 { return; }
    var workspace: u8[>..] = [];
    path::workspace(if file.len > 0 && file[0] == '/' { path::parent(file) } else { cwd }, workspace);
    var config: u8[>..] = [];
    path::join(workspace, ".helix/languages.toml", config);
    if path::regular(path::metadata(config)) { out.append(config); }
}

fn language_config(cwd: const u8[:], file: const u8[:], trusted: bool, out: u8[>..]&) {
    user_languages(out);
    if !trusted { return; }
    var config: u8[>..] = [];
    project_config(cwd, file, config);
    if config.len > 0 && read_file(config, out) { out.push('\n'); }
}

// Track each [[language]] table separately so name can appear after the
// option. A later per-user or trusted project override wins for that key.
fn language_option(user: const u8[:], lang: const u8[:], key: const u8[:]) -> const u8[:] {
    var reader = toml::Reader {};
    var name: u8[>..] = [];
    var raw = user[..0];
    var previous = user[..0];
    while toml::next(user, reader) {
        if reader.header && reader.section == "language" {
            if name == lang && raw.len > 0 { previous = raw; }
            name.clear();
            raw = user[..0];
            continue;
        }
        if reader.header { continue; }
        if starts_with(reader.section, "language.") {
            let group = reader.section[9..];
            if key.len > group.len && starts_with(key, group) && key[group.len] == '.' &&
               key[group.len + 1..] == reader.key { raw = user[reader.start..reader.end]; }
            continue;
        }
        if reader.section != "language" { continue; }
        if reader.key == "name" {
            name.clear();
            let _ = toml::decode(user[reader.start..reader.end], name);
        }
        if reader.key == key { raw = user[reader.start..reader.end]; }
    }
    if name == lang && raw.len > 0 { return raw; }
    previous
}

fn server_names(user: const u8[:], lang: const u8[:], out: u8[>..]&) {
    let raw = language_option(user, lang, "language-servers");
    if raw.len == 0 { out.append(language(lang).servers); return; }
    for entry in toml::elements(raw) {
        let item = if starts_with(entry, "{") { toml::field(entry, "name") } else { entry };
        if item.len == 0 { continue; }
        if out.len > 0 { out.push(0); }
        let _ = toml::decode(item, out);
    }
}

fn language_features(user: const u8[:], lang: const u8[:], plan: ServerConfig&) {
    let raw = language_option(user, lang, "language-servers");
    if raw.len == 0 {
        let only, excluded = feature_filters(lang, plan.name);
        plan.only.append(only);
        plan.excluded.append(excluded);
        return;
    }
    for entry in toml::elements(raw) {
        if !starts_with(entry, "{") { continue; }
        var name: u8[>..] = [];
        if !toml::decode(toml::field(entry, "name"), name) || name != plan.name { continue; }
        let _ = toml::array(toml::field(entry, "only-features"), plan.only, 0);
        let _ = toml::array(toml::field(entry, "except-features"), plan.excluded, 0);
        return;
    }
}

fn workspace(user: const u8[:], lang: const u8[:], file: const u8[:], cwd: const u8[:],
             out: u8[>..]&, root_dirs: const u8[:] = "") {
    let _ = workspace_info(user, lang, file, cwd, out, root_dirs);
}

fn workspace_info(user: const u8[:], lang: const u8[:], file: const u8[:], cwd: const u8[:],
                  out: u8[>..]&, root_dirs: const u8[:] = "") -> bool {
    var roots: u8[>..] = [];
    if !toml::array(language_option(user, lang, "roots"), roots, 0) { roots.append(language(lang).roots); }
    var configured: u8[>..] = [];
    if !toml::array(language_option(user, lang, "workspace-lsp-roots"), configured, 0) {
        configured.append(root_dirs);
    }
    find_workspace_info(file, cwd, roots, out, configured)
}

fn write_scalar(out: u8[>..]&, raw: const u8[:]) {
    if raw == "true" || raw == "false" { out.append(raw); return; }
    var s: u8[>..] = [];
    if !toml::decode(raw, s) { out.append("null"); return; }
    if raw.len > 0 && raw[0] != '"' && raw[0] != '\'' {
        let i, integral = parse_int(raw);
        if integral { format(out, i); return; }
        let f, number = parse_flt(raw);
        if number { json::format_number(out, f); return; }
    }
    json::format_string(out, s);
}

fn write_key(out: u8[>..]&, key: const u8[:]) {
    var name: u8[>..] = [];
    let _ = toml::decode(key, name);
    json::format_key(out, name);
}

recursive fn write_config(out: u8[>..]&, raw: const u8[:], depth: i64 = 0) {
    if depth > 64 || raw.len == 0 { out.append("null"); return; }
    let table = raw[0] == '{';
    if raw.len < 2 || (!table && raw[0] != '[') { write_scalar(out, raw); return; }
    out.push(raw[0]);
    let body = raw[1..raw.len - 1];
    var p = toml::skip(body, 0);
    var first = true;
    while p >= 0 && p < body.len {
        let end = toml::value_end(body, p, true);
        if end <= p { break; }
        if !first { out.push(','); }
        first = false;
        if table {
            let eq = toml::key_end(body, p, '=');
            if eq < p || eq >= end { out.append("\"invalid\":null"); break; }
            write_key(out, body[p..eq]);
            p = eq + 1;
        }
        write_config(out, trim(body[p..end]), depth + 1);
        p = toml::advance(body, end);
    }
    out.push(if table { '}' } else { ']' });
}

// TOML's dotted settings become nested JSON objects. Preserve sibling keys
// from separate sections such as rust-analyzer.check and rust-analyzer.cargo.
struct Property { parent: i64, a: i64, b: i64, start: i64 = 0, end: i64 = 0 }
root struct Settings {
    properties: Property[>..] = [],
    names: u8[>..] = [],
    values: u8[>..] = [],
}

fn set_property(settings: Settings&, key: const u8[:], raw: const u8[:]) {
    var parent = -1;
    for name in split(key, '.') {
        var found = -1;
        for p, i in settings.properties {
            if p.parent == parent && settings.names[p.a..p.b] == name { found = i; break; }
        }
        if found < 0 {
            let start = settings.names.len;
            settings.names.append(name);
            found = settings.properties.len;
            settings.properties.push(Property { parent: parent, a: start, b: settings.names.len, .. });
        }
        parent = found;
    }
    if parent < 0 { return; }
    settings.properties[parent].start = settings.values.len;
    write_config(settings.values, raw);
    settings.properties[parent].end = settings.values.len;
}

recursive fn write_properties(settings: const Settings&, out: u8[>..]&, parent: i64 = -1) {
    out.push('{');
    var first = true;
    for p, i in settings.properties {
        if p.parent != parent { continue; }
        if !first { out.push(','); }
        first = false;
        json::format_key(out, settings.names[p.a..p.b]);
        if p.start < p.end { out.append(settings.values[p.start..p.end]); }
        else { write_properties(settings, out, i); }
    }
    out.push('}');
}

fn environment_variable(plan: ServerConfig&, key: const u8[:], raw: const u8[:]) {
    var value: u8[>..] = [];
    if !toml::decode(raw, value) || key.len == 0 || find(key, "=") >= 0 ||
       find(key, "\x00") >= 0 || find(value, "\x00") >= 0 { return; }
    format(plan.environment, key, "=", value);
    plan.environment.push(0);
}

fn config_option(plan: ServerConfig&, settings: Settings&, key: const u8[:], raw: const u8[:]) {
    if raw.len == 0 { return; }
    if key == "command" {
        plan.program.clear();
        let _ = toml::decode(raw, plan.program);
    } else if key == "args" {
        plan.arguments.clear();
        let _ = toml::array(raw, plan.arguments, 0);
    } else if key == "required-root-patterns" {
        plan.required_roots.clear();
        plan.require_root = true;
        let _ = toml::array(raw, plan.required_roots, 0);
    } else if key == "environment" {
        for entry in toml::elements(raw) {
            let eq = toml::key_end(entry, 0, '=');
            if eq <= 0 { continue; }
            var name: u8[>..] = [];
            if toml::decode(trim(entry[..eq]), name) { environment_variable(plan, name, trim(entry[eq + 1..])); }
        }
    } else if starts_with(key, "environment.") {
        environment_variable(plan, key[12..], raw);
    } else if key == "timeout" {
        let value, ok = parse_int(raw);
        if ok { plan.timeout = clamp(value, 1, 3600); }
    } else if key == "config" {
        plan.settings.clear();
        write_config(plan.settings, raw);
    } else if starts_with(key, "config.") {
        set_property(settings, key[7..], raw);
    }
}

fn configure(user: const u8[:], name: const u8[:], plan: ServerConfig&) {
    let builtin = server(name);
    plan.program.append(builtin.program);
    plan.arguments.append(builtin.args);
    plan.name.append(name);
    plan.timeout = builtin.timeout;
    plan.settings.append(builtin.config);
    var section: u8[>..] = [];
    format(section, "language-server.", name);
    var reader = toml::Reader {};
    var settings = Settings {};
    while toml::next(user, reader) {
        if reader.header { continue; }
        let raw = user[reader.start..reader.end];
        if reader.section == "language-server" && reader.key == name {
            for member in toml::elements(raw) {
                let eq = toml::key_end(member, 0, '=');
                if eq > 0 { config_option(plan, settings, trim(member[..eq]), trim(member[eq + 1..])); }
            }
        } else if reader.section == section {
            config_option(plan, settings, reader.key, raw);
        } else if reader.section.len > section.len && starts_with(reader.section, section) &&
                  reader.section[section.len] == '.' {
            var key: u8[>..] = [];
            format(key, reader.section[section.len + 1..], ".", reader.key);
            config_option(plan, settings, key, raw);
        }
    }
    if settings.properties.len > 0 {
        plan.settings.clear();
        write_properties(settings, plan.settings);
    }
}

fn matches_roots(dir: const u8[:], roots: const u8[:]) -> bool {
    var entries: u8[>..] = [];
    var candidate: u8[>..] = [];
    for marker in split(roots, '\x00') {
        if marker.len == 0 { continue; }
        if find(marker, "*") >= 0 || find(marker, "?") >= 0 || find(marker, "{") >= 0 {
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
