// helix-loader/src/config.rs::user_lang_config. Parse each input as a
// separate TOML document. Merge named language tables to depth three.
// Compiled defaults are resolved later, without reparsing languages.toml.
namespace langconfig;

import os;
import stdx.path;
import loader.toml_tree;
import loader.toml_error;
import loader.toml_value;

fn add(t: toml::Tree&, source: const u8[:], err: u8[>..]&) -> bool {
    // The built-in array already exists, so two definitions of the same
    // language in the first user file are merged too.
    if t.entries.len == 0 && toml::document(t, "language=[]\n[language-server]") < 0 {
        err.append("Cannot initialize language configuration");
        return false;
    }
    let root = toml::document(t, source);
    if root < 0 { toml::explain_fault(t, source, err); return false; }
    toml::merge(t, 0, root, 3);
    toml::sort_tables(t, 0);
    true
}

fn profile(t: const toml::Tree&, name: const u8[:]) -> i64 {
    var i = toml::first(t, toml::member(t, 0, "language"));
    while i >= 0 {
        if toml::text(t, i, "name") == name { return i; }
        i = t.entries[i].next;
    }
    -1
}

fn server(t: const toml::Tree&, name: const u8[:]) -> i64 {
    toml::member(t, toml::member(t, 0, "language-server"), name)
}

// The trust decision belongs to this file's workspace, which can differ
// from the editor's working directory in a split or a picker preview.
fn project_path(cwd: const u8[:], file: const u8[:], out: u8[>..]&) {
    if cwd.len == 0 { return; }
    var workspace: u8[>..] = [];
    path::workspace(if file.len > 0 && file[0] == '/' { path::parent(file) } else { cwd }, workspace);
    path::join(workspace, ".helix/languages.toml", out);
}

fn project_config(cwd: const u8[:], file: const u8[:], out: u8[>..]&) {
    var config: u8[>..] = [];
    project_path(cwd, file, config);
    if path::regular(path::metadata(config)) { out.append(config); }
}

fn user_paths(out: u8[>..]&) {
    var helix: u8[>..] = [];
    var own: u8[>..] = [];
    if !path::config_base(helix) || !path::editor_config(own) { return; }
    helix.append("/helix");
    for dir in [helix, own] {
        var path: u8[>..] = [];
        path::join(dir, "languages.toml", path);
        if path::regular(path::metadata(path)) { out.append(path); out.push(0); }
    }
}

fn locations(cwd: const u8[:], file: const u8[:], trusted: bool, out: u8[>..]&) {
    user_paths(out);
    if trusted { project_config(cwd, file, out); }
}

fn read(t: toml::Tree&, cwd: const u8[:], file: const u8[:], trusted: bool, err: u8[>..]&) -> bool {
    var paths: u8[>..] = [];
    locations(cwd, file, trusted, paths);
    for path in split(paths, 0) {
        if path.len == 0 { continue; }
        var source: u8[>..] = [];
        // A file that cannot be read counts as absent, as it does in Rust.
        var ignored: u8[>..] = [];
        if path::read_text(path, source, ignored) && !add(t, source, err) { return false; }
    }
    true
}
