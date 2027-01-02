// Port of helix-loader/src/grammar.rs: which grammars there are and where
// their sources come from. A scanner cannot leave the machine that runs it.
// Still, a workspace must have a current trust record to supply sources,
// even when the editor accepts local configuration without prompting.
namespace grammar;
import os;
import stdx.path;
import stdx.token_list;
import loader.toml_tree;
import loader.toml_value;
import loader.language_config;
import loader.language_schema;
import stdx.bundle;
import loader.workspace_trust;

// Linux allows 255 bytes per component. Leave room for the .tsg suffix.
const MAX_NAME = 251;

struct Source {
    name: u8[..MAX_NAME] = "",
    remote: u8[..1024] = "",
    rev: u8[..128] = "",
    subpath: u8[..512] = "",
    is_local: bool = false,
    local: u8[..4096] = "",
}

root struct Plan {
    grammars: Source[>..] = [],
    selection: u8[>..] = [],
    only: bool = false,
}

fn identifier(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > MAX_NAME || name[0] == '.' || name[0] == '-' { return false; }
    for ch in name {
        if !ascii::is_alnum(ch) && ch != '-' && ch != '_' && ch != '+' && ch != '.' { return false; }
    }
    true
}

fn member(filter: const u8[:], name: const u8[:]) -> bool {
    for item in split(filter, ',') {
        if trim(item) == name { return true; }
    }
    false
}

fn selected(plan: const Plan&, name: const u8[:], filter: const u8[:]) -> bool {
    if filter.len > 0 { return member(filter, name); }
    var at = 0;
    while at < plan.selection.len {
        if token_list::next(plan.selection, at) == name { return plan.only; }
    }
    !plan.only
}

fn insert(plan: Plan&, source: const Source&) -> bool {
    if !identifier(source.name) { return false; }
    if source.is_local && (source.remote.len != 0 || source.rev.len != 0 || source.subpath.len != 0) { return false; }
    if !source.is_local {
        if source.remote.len == 0 || source.rev.len == 0 || source.remote[0] == '-' ||
           source.rev[0] == '-' || starts_with(source.subpath, "/") { return false; }
        for part in split(source.subpath, '/') { if part == ".." { return false; } }
    }
    for &entry in plan.grammars {
        if entry.name == source.name { entry = source; return true; }
    }
    plan.grammars.push(source);
    true
}

fn selection_list(plan: Plan&, t: const toml::Tree&, list: i64) -> bool {
    plan.selection.clear();
    if !toml::is_array(t, list) { return false; }
    var i = toml::first(t, list);
    while i >= 0 {
        // Filter entries are comparison keys. Only validated Source
        // identifiers may be used for output and checkout paths.
        if !toml::is_string(t, i) { return false; }
        token_list::add(plan.selection, toml::text(t, i));
        i = t.entries[i].next;
    }
    true
}

// GrammarSelection is untagged. After merging arrays from all layers,
// the source editor accepts the first complete variant in declaration
// order. An ill-typed "only" can still leave a valid "except".
fn selection(plan: Plan&, t: const toml::Tree&, id: i64) -> bool {
    if id < 0 { return true; }
    plan.only = selection_list(plan, t, toml::member(t, id, "only"));
    plan.only || selection_list(plan, t, toml::member(t, id, "except"))
}

fn read_source(t: const toml::Tree&, id: i64, entry: Source&) -> bool {
    if !toml::record(t, id, 2, "name source") { return false; }
    let name = toml::text(t, toml::field(t, id, "name", 0));
    if !identifier(name) { return false; }
    entry.name.append(name);
    let source = toml::field(t, id, "source", 1);
    if !toml::is_table(t, source) { return false; }
    // GrammarSource is also untagged. A string path selects Local even
    // when other keys are present. An empty path is a local source too.
    // Fetch skips it, and build reports the failed directory lookup.
    let local = toml::member(t, source, "path");
    if toml::is_string(t, local) {
        let path = toml::text(t, local);
        if path.len > entry.local.cap || contains(path, 0) { return false; }
        entry.is_local = true;
        entry.local.append(path);
        return true;
    }
    let remote = toml::text(t, source, "git");
    let rev = toml::text(t, source, "rev");
    let subpath = toml::member(t, source, "subpath");
    if remote.len > entry.remote.cap || rev.len > entry.rev.cap || contains(remote, 0) || contains(rev, 0) { return false; }
    entry.remote.append(remote);
    entry.rev.append(rev);
    if subpath >= 0 {
        let path = toml::text(t, subpath);
        if !toml::is_string(t, subpath) || path.len > entry.subpath.cap || contains(path, 0) { return false; }
        entry.subpath.append(path);
    }
    true
}

fn configure(plan: Plan&, t: const toml::Tree&) -> bool {
    plan.grammars.clear();
    plan.selection.clear();
    plan.only = false;
    if !selection(plan, t, toml::member(t, 0, "use-grammars")) { return false; }
    let grammars = toml::member(t, 0, "grammar");
    if !toml::is_array(t, grammars) { return false; }
    var i = toml::first(t, grammars);
    while i >= 0 {
        var entry = Source {};
        if !read_source(t, i, entry) || !insert(plan, entry) { return false; }
        i = t.entries[i].next;
    }
    true
}

// The chain that anyhow prints for a document that is not valid TOML.
fn invalid_document(cause: const u8[:], err: u8[>..]&) -> bool {
    err.append("Could not parse languages.toml\n\nCaused by:");
    for line in split(cause, '\n') { format(err, "\n    ", line); }
    false
}

fn settings(plan: Plan&, err: u8[>..]&) -> bool {
    var tree = toml::Tree {};
    var defaults: u8[>..] = [];
    if !bundle::read("languages.toml", defaults) || toml::document(tree, defaults) < 0 { err.append("Invalid built-in languages.toml"); return false; }
    var cause: u8[>..] = [];
    var files: u8[>..] = [];
    langconfig::user_paths(files);
    for file in split(files, 0) {
        if file.len == 0 { continue; }
        var text: u8[>..] = [];
        var ignored: u8[>..] = [];
        if path::read_text(file, text, ignored) && !langconfig::add(tree, text, cause) { return invalid_document(cause, err); }
    }
    // Parse the bytes that were checked against the trust record. A
    // workspace path must not be re-opened between approval and parsing.
    var cwd: u8[>..] = [];
    var root: u8[>..] = [];
    var local: u8[>..] = [];
    if !path::working_dir(cwd) { err.append("Cannot determine the working directory"); return false; }
    path::workspace(cwd, root);
    path::join(root, ".helix/languages.toml", local);
    if path::metadata(local).exists {
        var project = trust::Files { want_languages: true, .. };
        if trust::settings_status(root, project) == trust::Status.Trusted {
            if !langconfig::add(tree, project.languages, cause) { return invalid_document(cause, err); }
        } else {
            print("Note: workspace `", local, "` was skipped because the workspace is not trusted. Run ",
                  "`:workspace-trust` from an interactive helix session in this workspace to opt in.");
        }
    }
    if !langconfig::validate_grammars(tree, err) { return false; }
    if configure(plan, tree) { return true; }
    // A name, address or path that the build directory cannot hold.
    err.append("Invalid grammar configuration");
    false
}
