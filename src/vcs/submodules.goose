// helix-vcs/src/git.rs::status includes staged gitlinks and dirty nested
// checkouts. Query each checkout through the same filter-disabled plumbing
// as its parent. A submodule path is usable only if the index confirms a
// gitlink and every component below the worktree root is a real directory.
namespace vcs;

import std;
import stdx.path;
import vcs.status;

let SUBMODULE_PATHS: const u8[:] =
    "config\x00-z\x00--no-includes\x00--file\x00.gitmodules\x00--get-regexp\x00^submodule\\..*\\.(path|ignore)$";
let SUBMODULE_OPTIONS: const u8[:] = "config\x00-z\x00--get-regexp\x00^(submodule\\..*\\.ignore|diff\\.ignoresubmodules)$";
let MODULE_METADATA_LIMIT: i64 = 128 * 1024;

enum Ignore { None, Untracked, Dirty, All, Invalid }

fn ignore_policy(value: const u8[:]) -> Ignore {
    if value == "all" { return Ignore.All; }
    if value == "dirty" { return Ignore.Dirty; }
    if value == "untracked" { return Ignore.Untracked; }
    if value == "none" { return Ignore.None; }
    Ignore.Invalid
}

struct Submodule {
    name_a: i64, name_b: i64, top: i64,
    full_a: i64 = 0,
    path_a: i64 = 0, path_b: i64 = 0,
    ignore: Ignore = Ignore.None,
    linked: bool = false,
    listed: bool = false,
}

// Append each checkout's children to the same bounded queue. During a
// probe, first..entries.len contains only that checkout's declarations.
// Relative paths match its index. Full paths select a checkout from the
// outer repository. The top-level gitlink is the only one reported.
struct Submodules {
    entries: Submodule[..1024] = [],
    names: u8[..131072] = [],
    cursor: i64 = -1, first: i64 = 0, failure: i64 = -1,
}

fn have_submodules(root: const u8[:]) -> bool {
    var file: u8[>..] = [];
    path::join(root, ".gitmodules", file);
    let meta = path::metadata(file, false);
    path::regular(meta) && meta.size > 0 && meta.size <= MODULE_METADATA_LIMIT
}

// If .gitmodules was removed from the worktree, use the index blob
// and then HEAD. Porcelain already provides both object names for
// deleted or replaced files, so ordinary repositories need no extra
// Git process. An existing empty file overrides both fallbacks.
fn module_blob(root: const u8[:], listing: const u8[:], args: u8[>..]&) -> bool {
    if find(listing,".gitmodules\x00") < 0 { return false; }
    var file: u8[>..] = [];
    path::join(root,".gitmodules",file);
    let meta = path::metadata(file,false);
    if meta.exists && (meta.mode & 0xf000) != 0xa000 { return false; }
    let _ = parse_status(listing) { c, info =>
        if c.path == ".gitmodules" {
            let from_head = c.staged == ChangeKind.Deleted && info.head_mode == REGULAR;
            let oid = if from_head { info.head_oid } else { info.oid };
            if (from_head || info.mode == REGULAR) && valid_oid(oid) {
                format(args,"config\x00-z\x00--no-includes\x00--blob\x00",oid,
                       "\x00--get-regexp\x00^submodule\\..*\\.(path|ignore)$");
            }
            false
        } else { true }
    };
    args.len > 0
}

fn valid_module(path: const u8[:]) -> bool {
    if path.len == 0 || path.len > 4096 { return false; }
    for part in split(path, '/') {
        if part.len == 0 || part == "." || part == ".." || part == ".git" { return false; }
    }
    true
}

fn module_config(modules: Submodules&, input: const u8[:], initial: bool) {
    if input.len > MODULE_METADATA_LIMIT { return; }
    var policy = Ignore.Invalid;
    for line in split(input, 0) {
        let key, value, valid = split_once(line, '\n');
        if !initial && valid && key == "diff.ignoresubmodules" {
            policy = ignore_policy(value);
            continue;
        }
        if !valid || !starts_with(key, "submodule.") { continue; }
        let is_path = ends_with(key, ".path");
        let suffix = if is_path { 5 } else { 7 };
        if key.len <= 10 + suffix || (!is_path && !ends_with(key, ".ignore")) { continue; }
        let name = key[10..key.len - suffix];
        var at = -1;
        for entry, i in modules.entries[modules.first..] {
            if modules.names[entry.name_a..entry.name_b] == name { at = modules.first+i; break; }
        }
        if at < 0 {
            if !initial || modules.entries.len >= 1024 ||
               modules.names.len + name.len > MODULE_METADATA_LIMIT { continue; }
            at = modules.entries.len;
            let a = modules.names.len;
            modules.names.append(name);
            let top = if modules.cursor < 0 { at } else { modules.entries[modules.cursor].top };
            modules.entries.push(Submodule { name_a: a, name_b: modules.names.len, top: top, .. });
        }
        if is_path && initial && valid_module(value) {
            let start = modules.names.len;
            if start + value.len > MODULE_METADATA_LIMIT { continue; }
            if modules.cursor >= 0 {
                let parent = modules.entries[modules.cursor];
                let size = parent.path_b - parent.full_a + 1 + value.len;
                if size > 4096 || start + size > MODULE_METADATA_LIMIT { continue; }
                for i in parent.full_a..parent.path_b { modules.names.push(modules.names[i]); }
                modules.names.push('/');
            }
            modules.entries[at].full_a = start;
            modules.entries[at].path_a = modules.names.len;
            modules.names.append(value);
            modules.entries[at].path_b = modules.names.len;
        } else if !is_path {
            modules.entries[at].ignore = ignore_policy(value);
        }
    }
    // gix gives diff.ignoreSubmodules precedence over each local
    // submodule setting, independent of the order of config keys.
    if policy != Ignore.Invalid {
        for &entry in modules.entries[modules.first..] { entry.ignore = policy; }
    }
}

fn module_files(modules: const Submodules&, args: u8[>..]&) -> bool {
    args.append("ls-files\x00--stage\x00-z\x00--");
    let prefix = args.len;
    for entry in modules.entries[modules.first..] {
        if entry.path_a == entry.path_b { continue; }
        args.push(0);
        args.append(modules.names[entry.path_a..entry.path_b]);
    }
    args.len > prefix
}

fn module_checkout(root: const u8[:], name: const u8[:], need_git: bool = true) -> bool {
    var dir: u8[>..] = [];
    dir.append(root);
    for part in split(name, '/') {
        format(dir, "/", part);
        let meta = path::metadata(dir, false);
        if !meta.exists || (meta.mode & 0xf000) != 0x4000 { return false; }
    }
    if !need_git { return true; }
    dir.append("/.git");
    let git = path::metadata(dir, false);
    path::regular(git) || (git.exists && (git.mode & 0xf000) == 0x4000)
}

fn module_index(modules: Submodules&, listing: const u8[:]) {
    var pos = 0;
    while pos < listing.len {
        let length = find(listing[pos..], "\x00");
        if length < 0 { return; }
        let row = listing[pos..pos + length];
        pos += length + 1;
        if !starts_with(row, "160000 ") { continue; }
        let tab = find(row, "\t");
        if tab < 1 || row[tab - 1] != '0' { continue; }
        for &entry in modules.entries[modules.first..] {
            if modules.names[entry.path_a..entry.path_b] == row[tab + 1..] {
                entry.linked = true;
                break;
            }
        }
    }
}

// --ignore-submodules=dirty still reports a changed child HEAD.
// A missing gitlink or a staged change remains visible even under
// ignore=all. Apply that rule at each level before propagating dirtiness.
fn module_status(modules: Submodules&, status: u8[:], root: const u8[:]) -> bool {
    if modules.first == modules.entries.len && find(status," 160000 160000 ") < 0 { return status.len > 0; }
    var dirty = false;
    var hidden: i64[>..] = [];
    let _ = parse_status(status) { change, meta =>
        var hide = false;
        if meta.gitlink && meta.marker >= 0 && change.unstaged != ChangeKind.None {
            // gix reports checkout HEAD changes only for paths declared
            // in the active .gitmodules. Other transitions still apply.
            let moved = status[meta.marker] == 'M';
            hide = moved;
            for &entry in modules.entries[modules.first..] {
                if entry.linked && modules.names[entry.path_a..entry.path_b] == change.path {
                    entry.listed = true;
                    hide = moved && (entry.ignore == Ignore.All || entry.ignore == Ignore.Invalid);
                    break;
                }
            }
            if hide { hidden.push(meta.marker); }
        }
        if change.staged != ChangeKind.None || (!hide && change.unstaged != ChangeKind.None) { dirty = true; }
        true
    };
    for at in hidden { status[at] = '.'; }
    for entry in modules.entries[modules.first..] {
        if modules.failure < 0 && entry.linked && entry.ignore == Ignore.Invalid &&
           module_checkout(root,modules.names[entry.full_a..entry.path_b],false) {
            modules.failure = entry.top;
        }
    }
    dirty
}

fn module_path(modules: const Submodules&) -> const u8[:] {
    let entry = modules.entries[modules.cursor];
    modules.names[entry.full_a..entry.path_b]
}

fn select_module(modules: Submodules&, root: const u8[:]) -> bool {
    while modules.cursor + 1 < modules.entries.len {
        modules.cursor++;
        let entry = modules.entries[modules.cursor];
        if !entry.linked || entry.listed || modules.entries[entry.top].listed || entry.top == modules.failure ||
           entry.ignore == Ignore.All || entry.ignore == Ignore.Dirty { continue; }
        if entry.ignore == Ignore.Invalid { continue; }
        if module_checkout(root, module_path(modules)) {
            modules.first = modules.entries.len;
            return true;
        }
    }
    false
}

fn module_directory(modules: const Submodules&, args: u8[>..]&) {
    if modules.cursor >= 0 { format(args,"-C\x00",module_path(modules),"\x00"); }
}

// Once any descendant differs, later probes of the same top-level
// checkout cannot affect the displayed status.
fn module_changed(modules: Submodules&, data: u8[>..]&, limit: i64) {
    let top = modules.entries[modules.cursor].top;
    let entry = modules.entries[top];
    if entry.listed || modules.failure == top { return; }
    modules.entries[top].listed = true;
    let path = modules.names[entry.path_a..entry.path_b];
    if path.len + 48 <= limit - data.len {
        format(data, "1 .M S.M. 160000 160000 160000 0 0 ", path, "\x00");
    }
}

fn module_failure(modules: const Submodules&) -> const u8[:] {
    if modules.failure < 0 { return modules.names[..0]; }
    let entry = modules.entries[modules.failure];
    modules.names[entry.path_a..entry.path_b]
}
