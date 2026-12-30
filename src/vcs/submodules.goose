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
let SUBMODULE_OPTIONS: const u8[:] = "config\x00-z\x00--get-regexp\x00^submodule\\..*\\.ignore$";
let MODULE_METADATA_LIMIT: i64 = 128 * 1024;

enum Ignore { None, Untracked, Dirty, All }

struct Submodule {
    name_a: i64, name_b: i64,
    path_a: i64 = 0, path_b: i64 = 0,
    ignore: Ignore = Ignore.None,
    linked: bool = false,
    listed: bool = false,
    hide_at: i64 = -1,
}

struct Submodules {
    entries: Submodule[..1024] = [],
    names: u8[..131072] = [],
    cursor: i64 = -1,
}

fn have_submodules(root: const u8[:]) -> bool {
    var file: u8[>..] = [];
    path::join(root, ".gitmodules", file);
    let meta = path::metadata(file, false);
    path::regular(meta) && meta.size > 0 && meta.size <= MODULE_METADATA_LIMIT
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
    for line in split(input, 0) {
        let key, value, valid = split_once(line, '\n');
        if !valid || !starts_with(key, "submodule.") { continue; }
        let is_path = ends_with(key, ".path");
        let suffix = if is_path { 5 } else { 7 };
        if key.len <= 10 + suffix || (!is_path && !ends_with(key, ".ignore")) { continue; }
        let name = key[10..key.len - suffix];
        var at = -1;
        for entry, i in modules.entries {
            if modules.names[entry.name_a..entry.name_b] == name { at = i; break; }
        }
        if at < 0 {
            if !initial || modules.entries.len >= 1024 { continue; }
            at = modules.entries.len;
            let a = modules.names.len;
            modules.names.append(name);
            modules.entries.push(Submodule { name_a: a, name_b: modules.names.len, .. });
        }
        if is_path && initial && valid_module(value) {
            modules.entries[at].path_a = modules.names.len;
            modules.names.append(value);
            modules.entries[at].path_b = modules.names.len;
        } else if !is_path {
            modules.entries[at].ignore = if value == "all" { Ignore.All }
                else if value == "dirty" { Ignore.Dirty }
                else if value == "untracked" { Ignore.Untracked }
                else { Ignore.None };
        }
    }
}

fn module_files(modules: const Submodules&, args: u8[>..]&) -> bool {
    args.append("ls-files\x00--stage\x00-z\x00--");
    let prefix = args.len;
    for entry in modules.entries {
        if entry.path_a == entry.path_b { continue; }
        args.push(0);
        args.append(modules.names[entry.path_a..entry.path_b]);
    }
    args.len > prefix
}

fn module_checkout(root: const u8[:], name: const u8[:]) -> bool {
    var dir: u8[>..] = [];
    dir.append(root);
    for part in split(name, '/') {
        format(dir, "/", part);
        let meta = path::metadata(dir, false);
        if !meta.exists || (meta.mode & 0xf000) != 0x4000 { return false; }
    }
    dir.append("/.git");
    let git = path::metadata(dir, false);
    path::regular(git) || (git.exists && (git.mode & 0xf000) == 0x4000)
}

fn module_index(modules: Submodules&, listing: const u8[:], status: u8[:]) {
    var pos = 0;
    while pos < listing.len {
        let length = find(listing[pos..], "\x00");
        if length < 0 { return; }
        let row = listing[pos..pos + length];
        pos += length + 1;
        if !starts_with(row, "160000 ") { continue; }
        let tab = find(row, "\t");
        if tab < 1 || row[tab - 1] != '0' { continue; }
        for &entry in modules.entries {
            if modules.names[entry.path_a..entry.path_b] == row[tab + 1..] {
                entry.linked = true;
                break;
            }
        }
    }
    // --ignore-submodules=dirty still reports a changed child HEAD.
    // Respect an explicit 'all' for that case, preserving any staged change.
    let _ = parse_status(status) { change, meta =>
        if meta.mode == NO_REWRITE && meta.marker >= 0 && change.unstaged != ChangeKind.None {
            for &entry in modules.entries {
                if entry.linked && modules.names[entry.path_a..entry.path_b] == change.path {
                    entry.listed = true;
                    if entry.ignore == Ignore.All { entry.hide_at = meta.marker; }
                    break;
                }
            }
        }
        true
    };
    for entry in modules.entries {
        if entry.hide_at >= 0 { status[entry.hide_at] = '.'; }
    }
}

fn module_path(modules: const Submodules&) -> const u8[:] {
    let entry = modules.entries[modules.cursor];
    modules.names[entry.path_a..entry.path_b]
}

fn select_module(modules: Submodules&, root: const u8[:]) -> bool {
    while modules.cursor + 1 < modules.entries.len {
        modules.cursor++;
        let entry = modules.entries[modules.cursor];
        if !entry.linked || entry.listed || entry.ignore == Ignore.All || entry.ignore == Ignore.Dirty { continue; }
        if module_checkout(root, module_path(modules)) { return true; }
    }
    false
}
