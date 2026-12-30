// helix-vcs/src/git.rs. Use the user's Git plumbing with separate argv entries,
// no shell expansion, and no worktree writes. The baseline is the committed
// blob, including when a second version has already been staged.
namespace vcs;

import std;
import platform.process;
import vcs.status;
import vcs.attributes;
import stdx.path;

root struct ReviewRevision {
    target_commit: u8[>..] = [],
    base_commit: u8[>..] = [],
    head_commit: u8[>..] = [],
    branch: u8[>..] = [],
}

fn dirname(file: const u8[:]) -> const u8[:] {
    var i = file.len;
    while i > 0 && file[i - 1] != '/' { i--; }
    if i == 0 { return "."; }
    file[..max(i - 1, 1)]
}

fn basename(file: const u8[:]) -> const u8[:] {
    var i = file.len;
    while i > 0 && file[i - 1] != '/' { i--; }
    file[i..]
}

fn git_arguments(args: const u8[:], argv: u8[>..]&) {
    argv.append("--no-pager\x00--no-optional-locks\x00--literal-pathspecs\x00");
    argv.append("-c\x00core.fsmonitor=false\x00-c\x00core.hooksPath=/dev/null\x00");
    argv.append(args);
}

fn git(cwd: const u8[:], args: const u8[:], out: u8[>..]&) -> bool {
    var argv: u8[>..] = [];
    git_arguments(args, argv);
    return proc::run("git", argv, cwd, "", out) == 0;
}

fn git_line(cwd: const u8[:], args: const u8[:], out: u8[>..]&) -> bool {
    var buf: u8[>..] = [];
    if !git(cwd, args, buf) || buf.len == 0 { return false; }
    let end = if buf[buf.len - 1] == '\n' { buf.len - 1 } else { buf.len };
    out.append(buf[..end]);
    end > 0
}

fn resolve(cwd: const u8[:], reference: const u8[:], out: u8[>..]&) -> bool {
    if reference.len == 0 || find(reference, "\x00") >= 0 { return false; }
    var args: u8[>..] = [];
    // gix accepts the single-commit shorthand in rev_parse_single.
    let rev = if ends_with(reference, "^!") { reference[..reference.len - 2] } else { reference };
    format(args, "rev-parse\x00--verify\x00--end-of-options\x00", rev, "^{commit}");
    var commit: u8[>..] = [];
    if !git_line(cwd, args, commit) || (commit.len != 40 && commit.len != 64) { return false; }
    out.append(commit);
    true
}

// gix resolves a file symlink before both repository discovery and tree
// lookup. Keep the editor's visible document and sidecar paths unchanged.
fn real_file(file: const u8[:], out: u8[>..]&) -> bool {
    if file.len == 0 || ends_with(file, "/") || find(file, "\x00") >= 0 { return false; }
    return path::resolve_target(file, out);
}

fn branch_name(reference: const u8[:]) -> const u8[:] {
    for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] {
        if starts_with(reference, prefix) { return reference[prefix.len..]; }
    }
    reference
}

fn get_head_commit(file: const u8[:], out: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    return real_file(file, path) && resolve(dirname(path), "HEAD", out);
}

fn get_current_head_name(file: const u8[:], out: u8[>..]&) -> bool {
    var name: u8[>..] = [];
    var path: u8[>..] = [];
    if !real_file(file, path) || !git_line(dirname(path), "rev-parse\x00--symbolic-full-name\x00HEAD", name) {
        return false;
    }
    if name != "HEAD" { out.append(branch_name(name)); return true; }
    var id: u8[>..] = [];
    if !get_head_commit(file, id) { return false; }
    out.append(id[..8]);
    true
}

fn read_attributes(cwd: const u8[:], name: const u8[:]) -> Attributes {
    var args: u8[>..] = [];
    format(args, ATTRIBUTES, name);
    var attrs: u8[>..] = [];
    if git(cwd, args, attrs) { return attributes(attrs); }
    Attributes {}
}

fn blob_tab(entry: const u8[:]) -> i64 {
    // Reject directories, symlinks and submodules even when the object
    // listed by ls-tree has type blob.
    if !starts_with(entry, "100644 blob ") && !starts_with(entry, "100755 blob ") { return -1; }
    let tab = find(entry, "\t");
    if tab != 52 && tab != 76 { return -1; }
    tab
}

fn read_blob(file: const u8[:], commit: const u8[:], out: u8[>..]&, allow_missing: bool,
             trusted: bool = false) -> bool {
    let dir = dirname(file);
    let name = basename(file);
    if name.len == 0 || find(file, "\x00") >= 0 { return false; }
    var args: u8[>..] = [];
    format(args, "ls-tree\x00-z\x00", commit, "\x00--\x00", name);
    var entry: u8[>..] = [];
    if !git(dir, args, entry) { return false; }
    if entry.len == 0 { return allow_missing; }
    let tab = blob_tab(entry);
    if tab < 0 { return false; }
    args.clear();
    let attr = read_attributes(dir, name);
    if trusted && attr.filter {
        // Explicit trust allows Git's normal worktree conversion pipeline,
        // including ident attributes, encoding and configured smudge filters.
        var prefix: u8[>..] = [];
        if !git(dir, "rev-parse\x00--show-prefix", prefix) { return false; }
        if ends_with(prefix, "\n") { prefix.pop_n(1); }
        format(args, "cat-file\x00--filters\x00--path=", prefix, name, "\x00", entry[12..tab]);
        return git(dir, args, out);
    }
    format(args, "cat-file\x00blob\x00", entry[12..tab]);
    var data: u8[>..] = [];
    if !git(dir, args, data) { return false; }
    var settings: u8[>..] = [];
    if attr.eol < 0 && find(data, "\n") >= 0 { let _ = git(dir, EOL_CONFIG, settings); }
    return worktree(attr, settings, entry[12..tab], data, out);
}

fn get_diff_base(file: const u8[:], out: u8[>..]&, trusted: bool = false) -> bool {
    var path: u8[>..] = [];
    return real_file(file, path) && read_blob(path, "HEAD", out, false, trusted && path == file);
}

fn get_revision_file(file: const u8[:], commit: const u8[:], out: u8[>..]&) -> bool {
    var revision: u8[>..] = [];
    var path: u8[>..] = [];
    return real_file(file, path) && resolve(dirname(path), commit, revision) && read_blob(path, revision, out, true);
}

fn get_review_base(file: const u8[:], reference: const u8[:], rev: ReviewRevision&, out: u8[>..]&) -> bool {
    rev.head_commit.clear();
    rev.target_commit.clear();
    rev.base_commit.clear();
    rev.branch.clear();
    var path: u8[>..] = [];
    if !real_file(file, path) { return false; }
    let dir = dirname(path);
    if !resolve(dir, "HEAD", rev.head_commit) || !resolve(dir, reference, rev.target_commit) { return false; }
    var args: u8[>..] = [];
    format(args, "merge-base\x00", rev.head_commit, "\x00", rev.target_commit);
    if !git_line(dir, args, rev.base_commit) { return false; }
    var reference_name: u8[>..] = [];
    if git_line(dir, "symbolic-ref\x00-q\x00HEAD", reference_name) {
        rev.branch.append(branch_name(reference_name));
    }
    return read_blob(path, rev.base_commit, out, true);
}

fn get_root(cwd: const u8[:], root: u8[>..]&) -> bool {
    git_line(cwd, "rev-parse\x00--show-toplevel", root)
}

let DRIVER_KEYS: const u8[:] = "config\x00-z\x00--name-only\x00--get-regexp\x00^filter\\..*\\.(clean|process)$";

fn status_arguments(keys: const u8[:], args: u8[>..]&) {
    // git status may clean modified worktree entries. Disable external
    // drivers here as well as avoiding smudge filters in read_blob.
    for key in split(keys, '\x00') {
        if key.len <= 7 { continue; }
        let suffix = if ends_with(key, ".clean") { 6 } else { 8 };
        if key.len <= suffix { continue; }
        format(args, "-c\x00", key, "=\x00-c\x00", key[..key.len - suffix], ".required=false\x00");
    }
    args.append("status\x00--porcelain=v1\x00-z\x00--untracked-files=all\x00--ignore-submodules=all\x00--renames");
}

fn changed_files(cwd: const u8[:], out: u8[>..]&) -> bool {
    var keys: u8[>..] = [];
    let _ = git(cwd, DRIVER_KEYS, keys);
    var args: u8[>..] = [];
    status_arguments(keys, args);
    return git(cwd, args, out);
}

fn for_each_changed_file<F>(cwd: const u8[:]) -> bool {
    var data: u8[>..] = [];
    if !changed_files(cwd, data) { return false; }
    var root: u8[>..] = [];
    if !get_root(cwd, root) { return false; }
    var queries: u8[>..] = [];
    var blobs: u8[>..] = [];
    if index_queries(data, queries) {
        var argv: u8[>..] = [];
        git_arguments(index_contents(queries), argv);
        if proc::run("git", argv, root, queries, blobs) != 0 { blobs.clear(); }
    }
    return merged_status(root, data, blobs) { change => F(change) };
}
