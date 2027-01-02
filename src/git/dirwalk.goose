// The walk of gix-dir 0.27 that finds untracked files. See LICENSE-gitoxide.
namespace git;

import std;
import binary;
import platform.linux;
import stdx.path;
import git.attributes;
import git.changes;
import git.files;
import git.glob;
import git.hash;
import git.ignore;
import git.index;
import git.mapping;
import git.repository;
import git.store;
import git.tree;
import git.worktree;

// What to look for: all files, or only whether there is a file or anything
// that Git would show with collapsed directories.
enum Scope { Nothing, All, AnyFile, AnyEntry }

// A directory whose names are being visited. first..last are its entries
// in the index. The counts decide whether Git would show the directory as
// one collapsed entry.
struct WalkLevel {
    fd: i64, length: i64, names: i64, at: i64, first: i64, last: i64, tracked: bool,
    kept: i64 = 0, untracked: i64 = 0, whole: bool = true,
}

// Names of open directories: a type byte or zero, the name and NUL.
root struct Visit {
    dir: u8[>..] = [],
    names: u8[>..] = [],
    levels: WalkLevel[>..] = [],
}

// DT_* of readdir.
let ENTRY_DIRECTORY: u8 = 4;
let ENTRY_FILE: u8 = 8;
let ENTRY_LINK: u8 = 10;

fn entry_kind(fd: i64, name: const u8[:], kind: u8) -> u8 {
    if kind != 0 { return kind; }
    var stat = FileStat {};
    if stat_file(fd, name, stat) < 0 { return 0; }
    (stat.mode >> 12) as! u8
}

// Append the names in an open directory.
fn list_names(fd: i64, out: u8[>..]&) -> bool {
    var data: u8[32768] = [0;32768];
    loop {
        let n = unix::hx_getdents(data[..], fd);
        if n <= 0 { return n == 0; }
        var at = 0;
        while at < n {
            let size = binary::u16le(data, at+16) as i64;
            let record = data[at+19..at+size];
            let name = record[..find(record, "\0")];
            if name != "." && name != ".." {
                if name.len+2 > unix::document_limit()-out.len { return false; }
                out.push(entry_kind(fd, name, data[at+18]));
                out.append(name);
                out.push(0);
            }
            at += size;
        }
    }
}

// The first entry from a to b that does not sort before the directory,
// name and tail. All of the entries are inside the directory.
fn lower_entry(index: const Index&, a: i64, b: i64, skip: i64, name: const u8[:], tail: const u8[:]) -> i64 {
    var low = a;
    var high = b;
    while low < high {
        let middle = (low+high)/2;
        let rest = entry_path(index, index.entries[middle])[skip..];
        var order = compare(rest[..min(rest.len, name.len)], name);
        if order == 0 { order = compare(rest[name.len..], tail); }
        if order < 0 { low = middle+1; } else { high = middle; }
    }
    low
}

// What the index knows about a name. gix looks at the version of the
// current branch if there are several.
struct Tracked { found: bool = false, mode: i64 = 0, fixed: bool = false, first: i64 = 0, last: i64 = 0, skipped: bool = false }

fn tracked_entry(index: const Index&, level: WalkLevel, name: const u8[:], directory: bool) -> Tracked {
    var t = Tracked {};
    if level.first == level.last { return t; }
    let skip = if level.length == 0 { 0 } else { level.length+1 };
    var i = lower_entry(index, level.first, level.last, skip, name, "");
    while i < level.last && entry_path(index, index.entries[i])[skip..] == name {
        let e = index.entries[i];
        if entry_stage(e)%2 == 0 { t.found = true; t.mode = e.mode; t.fixed = e.flags & ENTRY_ASSUME_VALID != 0; }
        i++;
    }
    if t.found && !directory { return t; }
    t.first = lower_entry(index, i, level.last, skip, name, "/");
    t.last = lower_entry(index, t.first, level.last, skip, name, "0");
    if t.found || t.first == t.last { return t; }
    t.found = true;
    t.mode = MODE_TREE;
    // Directories outside a sparse checkout are not visited.
    t.skipped = t.last-t.first > 1 || index.entries[t.first].mode & MODE_TYPE == MODE_TREE;
    if t.last-t.first > 1 {
        for e in index.entries[t.first..t.last] {
            if e.flags & ENTRY_SKIP_WORKTREE == 0 { t.skipped = false; break; }
        }
    }
    t
}

// The positions of the entries in the order of their paths without case.
root struct FoldedIndex { order: i64[>..] = [] }

fn compare_folded(a: const u8[:], b: const u8[:]) -> i64 {
    for i in min(a.len, b.len) {
        let order = folded(a[i], true) as i64-folded(b[i], true);
        if order != 0 { return order; }
    }
    a.len-b.len
}

fn compare_entries(index: const Index&, a: i64, b: i64) -> i64 {
    let order = compare_folded(entry_path(index, index.entries[a]), entry_path(index, index.entries[b]));
    if order != 0 { order } else { a-b }
}

// Paths without capitals are in this order already.
fn fold_index(index: const Index&, out: FoldedIndex&) {
    var capitals: i64[>..] = [];
    var small: i64[>..] = [];
    for e, i in index.entries {
        var plain = true;
        for c in entry_path(index, e) { if c >= 'A' && c <= 'Z' { plain = false; break; } }
        if plain { small.push(i); } else { capitals.push(i); }
    }
    sort(capitals) { a, b => compare_entries(index, a, b) < 0 };
    var at = 0;
    for i in capitals {
        while at < small.len && compare_entries(index, small[at], i) < 0 { out.order.push(small[at]); at++; }
        out.order.push(i);
    }
    out.order.append(small[at..]);
}

// The first position whose path does not sort before file and tail.
fn lower_folded(index: const Index&, f: const FoldedIndex&, file: const u8[:], tail: const u8[:]) -> i64 {
    var low = 0;
    var high = f.order.len;
    while low < high {
        let middle = (low+high)/2;
        let path = entry_path(index, index.entries[f.order[middle]]);
        var order = compare_folded(path[..min(path.len, file.len)], file);
        if order == 0 { order = compare(path[file.len..], tail); }
        if order < 0 { low = middle+1; } else { high = middle; }
    }
    low
}

// Like tracked_entry with core.ignoreCase. As in gix, a file wins over a
// directory of that name, unless the first entry of the directory is a
// direct child of the one in the worktree, spelled alike.
fn folded_entry(index: const Index&, f: const FoldedIndex&, file: const u8[:]) -> Tracked {
    let inside = f.order[lower_folded(index, f, file, "/")..lower_folded(index, f, file, "0")];
    var first = index.entries.len;
    for i in inside { first = min(first, i); }
    let at = lower_folded(index, f, file, "");
    if at < f.order.len && same_name(entry_path(index, index.entries[f.order[at]]), file) {
        let e = index.entries[f.order[at]];
        let t = Tracked { found: true, mode: e.mode, fixed: e.flags & ENTRY_ASSUME_VALID != 0, .. };
        if inside.len == 0 || e.mode & MODE_TYPE == MODE_COMMIT { return t; }
        let child = entry_path(index, index.entries[first]);
        if !starts_with(child, file) || find(child[file.len+1..], "/") >= 0 { return t; }
    }
    if inside.len == 0 { return Tracked {}; }
    Tracked { found: true, mode: MODE_TREE, fixed: index.entries[first].flags & ENTRY_ASSUME_VALID != 0, .. }
}

fn directory_mode(mode: i64) -> bool { mode & MODE_TYPE == MODE_TREE || mode & MODE_TYPE == MODE_COMMIT }

// Whether a directory is a repository of its own.
fn nested_repository(repo: Repo&, dir: const u8[:], name: const u8[:]) -> bool {
    var file: u8[>..] = [];
    var found: u8[>..] = [];
    format(file, repo.work_dir, "/", dir, "/", name, "/.git");
    if !git_dir_at(file, found) { return false; }
    var own: u8[>..] = [];
    found.clear();
    !real_path(file, found) || !real_path(repo.git_dir, own) || found != own
}

fn enter_level(walk: Visit&, fd: i64, first: i64, last: i64, tracked: bool) -> bool {
    let names = walk.names.len;
    walk.levels.push(WalkLevel { fd: fd, length: walk.dir.len, names: names, at: names, first: first, last: last, tracked: tracked, .. });
    list_names(fd, walk.names)
}

fn close_walk(walk: Visit&) {
    for level in walk.levels { let _ = unix::hx_close(level.fd); }
    walk.levels.clear();
    walk.names.clear();
    walk.dir.clear();
}

fn read_failure(w: Worktree&, walk: const Visit&) -> bool {
    w.error.clear();
    format(w.error, "Failed to read the directory at '", w.root);
    if walk.dir.len > 0 { format(w.error, "/", walk.dir); }
    w.error.push('\'');
    false
}

// Return whether Git shows a finished directory as a single entry. Empty
// directories count for their parent.
fn leave_level(walk: Visit&) -> bool {
    let level = walk.levels.pop();
    let _ = unix::hx_close(level.fd);
    let empty = walk.names.len == level.names;
    walk.names.pop_n(walk.names.len-level.names);
    if walk.levels.len == 0 { return false; }
    let parent .= walk.levels[walk.levels.len-1];
    walk.dir.pop_n(walk.dir.len-parent.length);
    if empty {
        if level.tracked { parent.kept++; } else { parent.untracked++; }
        return false;
    }
    if level.whole && level.kept == 0 && level.untracked > 0 { return true; }
    parent.whole = false;
    false
}

// Look at the next name of the current directory. Enter it if it is a
// directory with something to find. Return false on failure.
fn visit_name(walk: Visit&, w: Worktree&, repo: Repo&, index: const Index&, f: const FoldedIndex&, s: IgnoreStack&, map: const BlobMap&,
              a: AttributeStack&, blobs: const BlobMap&, scope: Scope, out: Changes&) -> bool {
    let level .= walk.levels[walk.levels.len-1];
    let kind = walk.names[level.at];
    let start = level.at+1;
    let end = start+find(walk.names[start..], "\0");
    level.at = end+1;
    let name = walk.names[start..end];
    if same_name(name, ".git", w.options.fold) || kind == 0 { return true; }
    var file: u8[>..] = [];
    path::join(walk.dir, name, file);
    let t = if w.options.fold { folded_entry(index, f, file) } else { tracked_entry(index, level, name, kind == ENTRY_DIRECTORY) };
    if t.skipped { return true; }
    // gix does not look at files that Git was told not to check.
    let directory = if t.fixed { directory_mode(t.mode) } else { kind == ENTRY_DIRECTORY };
    let known = t.found && directory_mode(t.mode) == directory;
    let module = known && t.mode & MODE_TYPE == MODE_COMMIT;
    if (known && !directory) || (module && nested_repository(repo, walk.dir, name)) {
        level.kept++;
        return true;
    }
    if !known {
        // gix also reads the attributes there, without a use for them.
        if !enter_ignores(s, repo, map, walk.dir) || !enter_attributes(a, repo, blobs, walk.dir) {
            w.error.clear();
            w.error.append("Failed to update the excludes stack to see if a path is excluded");
            return false;
        }
        if ignored(s, file, directory) { return true; }
        let repository = directory && nested_repository(repo, walk.dir, name);
        if !directory || repository {
            level.untracked++;
            if !repository && kind != ENTRY_FILE && kind != ENTRY_LINK { return true; }
            if scope != Scope.All && out.list.len > 0 { return true; }
            let mode = if repository { 0 } else if kind == ENTRY_LINK { MODE_LINK } else { MODE_FILE };
            return if add_change(out, file, Found.Untracked, mode) { true } else { read_failure(w, walk) };
        }
    }
    let fd = unix::hx_opendir_at(name, level.fd);
    // It can have gone since its name was read.
    if fd < 0 && gone(fd) { return true; }
    walk.dir.clear();
    walk.dir.append(file);
    if fd < 0 || !enter_level(walk, fd, t.first, t.last, known) { read_failure(w, walk) } else { true }
}

// Find files that are neither in the index nor ignored. A repository in
// the worktree counts as one entry.
fn walk_untracked(w: Worktree&, repo: Repo&, index: const Index&, s: IgnoreStack&, map: const BlobMap&,
                  a: AttributeStack&, blobs: const BlobMap&, scope: Scope, out: Changes&) -> bool {
    var walk = Visit {};
    var f = FoldedIndex {};
    if w.options.fold { fold_index(index, f); }
    defer { close_walk(walk); }
    let root = unix::hx_open(w.root, unix::O_NONBLOCK, 0);
    if root < 0 || !enter_level(walk, root, 0, index.entries.len, true) { return read_failure(w, walk); }
    while walk.levels.len > 0 {
        if walk.levels[walk.levels.len-1].at == walk.names.len {
            if leave_level(walk) && scope == Scope.AnyEntry && out.list.len == 0 { let _ = add_change(out, "", Found.Untracked); }
            continue;
        }
        if !visit_name(walk, w, repo, index, f, s, map, a, blobs, scope, out) { return false; }
    }
    true
}
