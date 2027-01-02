// helix-core/src/config.rs::user_lang_loader. A restart, save, or
// debugger launch uses the currently loaded settings. A config refresh
// publishes a new user tree and the approved language files together.
namespace langconfig;

import stdx.path;
import loader.toml_tree;
import loader.language_config;
import loader.language_schema;
import platform.linux;

struct ProjectSource { first: i64, past: i64, end: i64 }

var loaded = false;
// Whether validate() has accepted the snapshot without any project file.
var checked = false;
var user_snapshot = toml::Tree {};
var projects: ProjectSource[>..] = [];
var project_bytes: u8[>..] = [];

fn copy_tree(dest: toml::Tree&, src: const toml::Tree&) {
    dest.entries.clear();
    dest.entries.append(src.entries);
    dest.data.clear();
    dest.data.append(src.data);
}

fn publish(user: const toml::Tree&, valid: bool) {
    copy_tree(user_snapshot, user);
    loaded = true;
    checked = valid;
}

fn clear_projects() {
    projects.clear();
    project_bytes.clear();
}

// Store one copy per workspace. An empty or absent file supplies no
// local commands and must not cause another filesystem lookup.
fn remember_project(root: const u8[:], source: const u8[:]) {
    if source.len == 0 { return; }
    var file: u8[>..] = [];
    path::join(root, ".helix/languages.toml", file);
    let first = project_bytes.len;
    if file.len + source.len > unix::document_limit()-first { return; }
    project_bytes.append(file);
    let past = project_bytes.len;
    project_bytes.append(source);
    projects.push(ProjectSource { first: first, past: past, end: project_bytes.len });
}

fn project_index(file: const u8[:]) -> i64 {
    for entry, id in projects {
        if project_bytes[entry.first..entry.past] == file { return id; }
    }
    -1
}

fn service_project(cwd: const u8[:], file: const u8[:], out: u8[>..]&) -> i64 {
    if !loaded { project_config(cwd, file, out); return -1; }
    if cwd.len == 0 || projects.len == 0 { return -1; }
    var name: u8[>..] = [];
    project_path(cwd, file, name);
    let id = project_index(name);
    if id >= 0 { out.append(name); }
    id
}

// Services must never see a partially valid command or environment.
fn service_config(t: toml::Tree&, cwd: const u8[:], file: const u8[:],
                  trusted: bool, err: u8[>..]&) -> bool {
    // Standalone service tools have no editor startup or reload event.
    if !loaded { return read(t, cwd, file, trusted, err) && validate(t, err); }
    copy_tree(t, user_snapshot);
    var path: u8[>..] = [];
    let id = if trusted { service_project(cwd, file, path) } else { -1 };
    if id < 0 { checked = checked || validate(t, err); return checked; }
    let entry = projects[id];
    add(t, project_bytes[entry.past..entry.end], err) && validate(t, err)
}
