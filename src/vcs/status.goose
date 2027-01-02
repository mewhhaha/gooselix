// helix-vcs/src/status.rs and the join of staged and unstaged changes in
// helix-vcs/src/git.rs::status.
namespace vcs;

import std;
import git.changes;
import git.status;
import platform.linux;
import stdx.path;

enum ChangeKind { None, Untracked, Added, Modified, Conflict, Deleted, Renamed }

fn label(kind: ChangeKind) -> const u8[:] {
    match kind {
        None => "",
        Untracked => "untracked",
        Added => "added",
        Modified => "modified",
        Conflict => "conflict",
        Deleted => "deleted",
        Renamed => "renamed",
    }
}

// Paths are relative to the root of the worktree. A file that was renamed
// in the index and then once more has passed by the name in via.
struct FileChange {
    path: const u8[:], from: const u8[:] = "", via: const u8[:] = "",
    staged: ChangeKind, unstaged: ChangeKind,
}

fn change_kind(kind: git::Found) -> ChangeKind {
    match kind {
        Consumed => ChangeKind.None, Added => ChangeKind.Added, Deleted => ChangeKind.Deleted,
        Modified => ChangeKind.Modified, Conflict => ChangeKind.Conflict,
        Untracked => ChangeKind.Untracked, Renamed => ChangeKind.Renamed,
    }
}

// The changes on one side of the index in the order of their paths. An
// entry and an untracked file can have the same path. Helix keeps the one
// that it learns about last: what took part in rename tracking, and before
// that the entry instead of a repository in its place.
fn arrival(change: git::Change) -> i64 {
    if change.mode != 0 { return 2; }
    if change.kind == git::Found.Untracked { 0 } else { 1 }
}

fn sorted_changes(c: const git::Changes&, out: i64[>..]&) {
    for change, i in c.list { if change.kind != git::Found.Consumed { out.push(i); } }
    let text = c.text[..];
    let list = c.list[..];
    sort(out) { a, b =>
        let p = list[a].path;
        let q = list[b].path;
        let order = path::component_order(text[p.start..p.end], text[q.start..q.end]);
        let late = arrival(list[b])-arrival(list[a]);
        order < 0 || (order == 0 && (late > 0 || (late == 0 && a < b)))
    };
    var kept = 0;
    for i in out {
        if kept > 0 && git::change_path(c, out[kept-1]) == git::change_path(c, i) { kept--; }
        out[kept] = i;
        kept++;
    }
    out.pop_n(out.len-kept);
}

fn find_change(c: const git::Changes&, order: const i64[:], file: const u8[:]) -> i64 {
    var low = 0;
    var high = order.len;
    while low < high {
        let middle = (low+high)/2;
        if path::component_order(git::change_path(c, order[middle]), file) < 0 { low = middle+1; } else { high = middle; }
    }
    if low < order.len && git::change_path(c, order[low]) == file { low } else { -1 }
}

fn source_path(c: const git::Changes&, i: i64) -> const u8[:] {
    if c.list[i].from < 0 { "" } else { git::change_path(c, c.list[i].from) }
}

// Call F with the changes of the worktree and then with those that are
// only staged, each in the order of their paths. A rename in the worktree
// continues the staged change of its source.
fn merge_changes<F>(staged: const git::Changes&, working: const git::Changes&) {
    var index: i64[>..] = [];
    var files: i64[>..] = [];
    var used: bool[>..] = [];
    sorted_changes(staged, index);
    sorted_changes(working, files);
    used.resize(index.len, false);
    for i in files {
        var change = FileChange {
            path: git::change_path(working, i), from: source_path(working, i),
            staged: ChangeKind.None, unstaged: change_kind(working.list[i].kind), ..
        };
        var at = find_change(staged, index, change.path);
        if (at < 0 || used[at]) && change.from.len > 0 { at = find_change(staged, index, change.from); }
        if at >= 0 && !used[at] {
            used[at] = true;
            change.staged = change_kind(staged.list[index[at]].kind);
            if change.staged == ChangeKind.Renamed {
                change.via = change.from;
                change.from = source_path(staged, index[at]);
            }
        }
        if !F(change) { return; }
    }
    for i, at in index {
        if used[at] { continue; }
        let change = FileChange {
            path: git::change_path(staged, i), from: source_path(staged, i),
            staged: change_kind(staged.list[i].kind), unstaged: ChangeKind.None, ..
        };
        if !F(change) { return; }
    }
}

// List the changes of the repository around cwd, whose worktree is root.
// Return false if that is not possible. error is the reason if the list is
// not complete.
fn for_each_changed_file<F>(cwd: const u8[:], trusted: bool, root: u8[>..]&, error: u8[>..]&) -> bool {
    var staged = git::Changes {};
    var working = git::Changes {};
    if !git::scan_status(cwd, trusted, root, staged, working, error) { return false; }
    merge_changes(staged, working) { change => F(change) };
    true
}
