// helix-loader/src/workspace_trust.rs. Trust entries are shared with
// Helix. A changed .helix directory invalidates explicit configuration trust.
namespace trust;
import os;
import platform.linux;
import stdx.string_list;
import stdx.path;
import stdx.directory;
import stdx.file_digest;
import stdx.fs;
import view.encoding;
import stdx.env;
import stdx.wtime.digest;
import loader.glob;
import term.settings;

enum Status { Trusted, Untrusted, Stale, Excluded }

fn storage(root: const u8[:], out: u8[>..]&) -> bool {
    if !path::base_dir("XDG_DATA_HOME", ".local/share", out) { return false; }
    out.append("/helix/workspace_trust/");
    wrt::sha256_hex(root, out);
    return true;
}

// Only retain the inputs that the caller will parse. Status checks
// and trust grants still stream the entire directory without copies.
root struct Files {
    want_config: bool = false,
    want_languages: bool = false,
    config: u8[>..] = [],
    languages: u8[>..] = [],
}

fn clear(files: Files&) {
    files.config.clear();
    files.languages.clear();
}

struct Level { path_len: i64, pos: i64, end: i64 }

// Directory enumeration is sorted per component, just like PathBuf::sort.
// Symlinks to files contribute the target's contents, never descend into
// a symlinked directory.
fn hash(root: const u8[:], out: u8[>..]&, files: Files&) -> bool {
    var folder: u8[>..] = [];
    path::join(root, ".helix", folder);
    let meta = path::metadata(folder);
    if !path::directory(meta) { return true; }
    // The top-level directory may itself be a dotfiles symlink.
    var name: u8[>..] = [];
    if !path::resolve_target(folder, name) { return false; }
    var entries: u8[>..] = [];
    if !disk::sorted_entries(name, meta, entries) { return false; }
    var stack: Level[>..] = [];
    stack.push(Level { path_len: name.len, pos: 0, end: entries.len });
    let relative = name.len+1;
    var state = wrt::Sha256 {};
    var label: u8[>..] = [];
    while stack.len > 0 {
        let i = stack.len-1;
        let level = stack[i];
        if level.pos >= level.end {
            let _ = stack.pop();
            if stack.len > 0 { entries.pop_n(entries.len-stack[stack.len-1].end); }
            continue;
        }
        var end = level.pos;
        while end < level.end && entries[end] != 0 { end += 1; }
        stack[i].pos = end+1;
        if end == level.pos { continue; }
        name.pop_n(name.len-level.path_len);
        name.push('/');
        name.append(entries[level.pos..end]);
        let direct = path::metadata(name, false);
        if !direct.exists { return false; }
        if (direct.mode&0xf000) == 0x4000 {
            let at = entries.len;
            if !disk::sorted_entries(name, direct, entries) { return false; }
            stack.push(Level { path_len: name.len, pos: at, end: entries.len });
        } else if path::regular(direct) || ((direct.mode&0xf000) == 0xa000 && path::regular(path::metadata(name))) {
            // PathBuf sorting uses native components. Hashing then uses
            // to_string_lossy, including for non-UTF-8 Linux filenames.
            label.clear();
            encoding::append_lossy(name[relative..], label);
            disk::hash_length(state, label.len);
            wrt::sha256_update(state, label);
            if files.want_config && name[relative..] == "config.toml" {
                if !disk::hash_file(state, name, true, true, files.config) { return false; }
            } else {
                let keep = files.want_languages && name[relative..] == "languages.toml";
                if !disk::hash_file(state, name, true, keep, files.languages) { return false; }
            }
        }
    }
    if state.length > 0 {
        var digest: u8[>..] = [];
        wrt::sha256_finish(state, digest);
        out.append("sha256:");
        wrt::digest_hex(digest, out);
    }
    return true;
}

// Use the bytes covered by the trust record for keymaps, language
// settings and grammar sources. A second read may see a different file.
fn snapshot_status(root: const u8[:], files: Files&) -> Status {
    clear(files);
    var file: u8[>..] = [];
    var record: u8[>..] = [];
    if !storage(root, file) || !path::load(file, record) { return Status.Untrusted; }
    var expected: u8[>..] = [];
    var path_ok = true;
    var excluded = false;
    for line in split(record, '\n') {
        let key, value, ok = split_once(line, '=');
        if !ok { continue; }
        if trim(key) == "path" { path_ok = trim(value) == root; }
        if trim(key) == "hash" { expected.append(trim(value)); }
        if trim(key) == "excluded" { excluded = trim(value) == "true"; }
    }
    if !path_ok { return Status.Untrusted; }
    if excluded { return Status.Excluded; }
    var current: u8[>..] = [];
    if !hash(root, current, files) || current != expected {
        clear(files);
        return Status.Stale;
    }
    return Status.Trusted;
}

// The configuration reads its files as text. One that is not counts as absent.
fn settings_status(root: const u8[:], files: Files&) -> Status {
    let state = snapshot_status(root, files);
    if !encoding::valid_utf8(files.config) { files.config.clear(); }
    if !encoding::valid_utf8(files.languages) { files.languages.clear(); }
    state
}

// A user glob or the insecure policy can grant access without a
// matching record. Only load these files after checking that policy.
// A file that cannot be read counts as absent, as it does in Rust.
fn read_implicit(root: const u8[:], files: Files&) {
    clear(files);
    var name: u8[>..] = [];
    var ignored: u8[>..] = [];
    path::join(root, ".helix/config.toml", name);
    if files.want_config { let _ = path::read_text(name, files.config, ignored); }
    name.clear();
    path::join(root, ".helix/languages.toml", name);
    if files.want_languages { let _ = path::read_text(name, files.languages, ignored); }
}

fn status(root: const u8[:]) -> Status {
    var unused = Files {};
    return snapshot_status(root, unused);
}

enum Change { Trust, Forget, Exclude }

fn change(root: const u8[:], to: Change) -> bool {
    var file: u8[>..] = [];
    if !storage(root, file) || find(root, "\n") >= 0 { return false; }
    if to == Change.Forget { return !path::regular(file) || unix::hx_unlink(file) == 0; }
    let excluded = to == Change.Exclude;
    var digest: u8[>..] = [];
    var unused = Files {};
    if !excluded && !hash(root, digest, unused) { return false; }
    var contents: u8[>..] = [];
    format(contents, "path = ", root, "\n");
    if digest.len > 0 { format(contents, "hash = ", digest, "\n"); }
    format(contents, "excluded = ", if excluded { "true" } else { "false" }, "\n");
    return path::mkdir_all(path::parent(file)) && disk::store(file, contents);
}

fn local_config(root: const u8[:]) -> bool {
    var name: u8[>..] = [];
    for file in [".helix/config.toml", ".helix/languages.toml"] {
        name.clear();
        path::join(root, file, name);
        if path::metadata(name).exists { return true; }
    }
    return false;
}

fn allowed(c: const editor::Config&, root: const u8[:], state: Status) -> bool, bool {
    if state == Status.Excluded { return false, false; }
    if state == Status.Trusted || c.trust_level == editor::TrustLevel.Insecure { return true, true; }
    var g = glob::Set {};
    var expanded: u8[>..] = [];
    for entry in split(c.trusted, 0) {
        if entry.len == 0 || !string_list::usable(entry) { continue; }
        expanded.clear();
        path::expand(entry, expanded);
        let pattern, ok = glob::compile_set(g, expanded, glob::Mode.Default);
        if ok && glob::matches(g, pattern, root) { return true, true; }
    }
    return false, c.trust_level == editor::TrustLevel.Servers || state == Status.Stale;
}
