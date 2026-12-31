// Revisions of local reviews. Nothing else in the editor runs git. Use the
// user's Git plumbing with separate argv entries, no shell expansion, and
// no worktree writes.
namespace review;

import std;
import platform.process;
import vcs.baseline;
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

fn get_revision_file(file: const u8[:], commit: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    var revision: u8[>..] = [];
    var path: u8[>..] = [];
    return real_file(file, path) && resolve(dirname(path), commit, revision) && vcs::read_revision(path, revision, out, err);
}

fn get_review_base(file: const u8[:], reference: const u8[:], rev: ReviewRevision&,
                   out: u8[>..]&, err: u8[>..]&) -> bool {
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
    return vcs::read_revision(path, rev.base_commit, out, err);
}

fn get_root(cwd: const u8[:], root: u8[>..]&) -> bool {
    git_line(cwd, "rev-parse\x00--show-toplevel", root)
}
