// helix-vcs/src/git.rs contextual errors returned by the JSON review CLI.
// Inspect repository objects instead of depending on localized Git stderr.
namespace review;

import vcs.git;
import stdx.path;

fn object_prefix(target: const u8[:], out: u8[>..]&) -> bool {
    if target.len < 4 || target.len > 40 { return false; }
    for ch in target {
        if ch >= 'A' && ch <= 'F' { out.push(ch + 32); }
        else if (ch >= 'a' && ch <= 'f') || (ch >= '0' && ch <= '9') { out.push(ch); }
        else { return false; }
    }
    true
}

fn traversal_error(dir: const u8[:], target: const u8[:], err: u8[>..]&) -> bool {
    var pos = target.len;
    while pos > 0 && ascii::is_digit(target[pos - 1]) { pos--; }
    if pos < 2 || (target[pos - 1] != '^' && target[pos - 1] != '~') { return false; }
    var number = 1;
    if pos < target.len {
        let n, valid = parse_int(target[pos..]);
        if !valid || n < 1 { return false; }
        number = n;
    }
    var commit: u8[>..] = [];
    if !vcs::resolve(dir, target[..pos - 1], commit) { return false; }
    var args: u8[>..] = [];
    var result: u8[>..] = [];
    if target[pos - 1] == '~' {
        format(args, "rev-list\x00--count\x00--first-parent\x00", commit);
        if !vcs::git_line(dir, args, result) { return false; }
        let count, valid = parse_int(result);
        if !valid || count < 1 || number < count { return false; }
        format(err, "delegate.traverse(NthAncestor(", number, ")) failed: \"", target[pos - 1..],
               "\": Commit ", commit[..7], " has ", count - 1,
               " ancestors along the first parent and ancestor number ", number, " is out of range");
    } else {
        format(args, "rev-list\x00--parents\x00-1\x00", commit);
        if !vcs::git_line(dir, args, result) { return false; }
        var count = 0;
        for c in result { if c == ' ' { count++; } }
        if number <= count { return false; }
        if pos == target.len { err.append("delegate.parent(NthParent(1)) failed: \"\""); }
        else { format(err, "unknown navigation: \"", target[pos..], "\""); }
        format(err, ": Commit ", commit[..7], " has ", count,
               " parents and parent number ", number, " is out of range");
    }
    true
}

fn unresolved(dir: const u8[:], target: const u8[:], err: u8[>..]&) {
    var args: u8[>..] = [];
    format(args, "rev-parse\x00--verify\x00--end-of-options\x00", target);
    var oid: u8[>..] = [];
    if vcs::git_line(dir, args, oid) && (oid.len == 40 || oid.len == 64) {
        args.clear();
        format(args, "cat-file\x00-t\x00", oid);
        var kind: u8[>..] = [];
        if vcs::git_line(dir, args, kind) && (kind == "tree" || kind == "blob") {
            format(err, "Git revision '", target, "' is not a commit: Last encountered object ",
                   oid[..7], " was ", kind, " while trying to peel to commit");
            return;
        }
    }
    format(err, "Cannot resolve Git revision '", target, "': ");
    if traversal_error(dir, target, err) { return; }
    if find(target, "..") >= 0 || ends_with(target, "^@") || starts_with(target, "^") {
        format(err, "revspec \"", target, "\" did not resolve to a single object");
        return;
    }
    format(err, "couldn't parse revision: \"", target, "\": ");
    var prefix: u8[>..] = [];
    if object_prefix(target, prefix) { format(err, "An object prefixed ", prefix, " could not be found"); }
    else if find(target, " ") >= 0 || ends_with(target, ".") || ends_with(target, ".lock") {
        err.append("An error occurred while trying to find a reference");
    } else { format(err, "The ref partially named \"", target, "\" could not be found"); }
}

fn revision_error(file: const u8[:], target: const u8[:], err: u8[>..]&) -> bool {
    var root: u8[>..] = [];
    var actual: u8[>..] = [];
    if !vcs::real_file(file, actual) { actual.clear(); actual.append(file); }
    let dir = path::parent(actual);
    if !vcs::get_root(dir, root) {
        format(err, "failed to discover git repo: Could not find a git repository in '", dir, "' or in any of its parents");
        return false;
    }
    var head: u8[>..] = [];
    if !vcs::get_head_commit(file, head) {
        var branch: u8[>..] = [];
        if vcs::git_line(dir, "symbolic-ref\x00HEAD", branch) {
            format(err, "Branch '", branch, "' does not have any commits");
            return false;
        }
    }
    var commit: u8[>..] = [];
    if !vcs::resolve(dir, target, commit) {
        unresolved(dir, target, err);
        return false;
    }
    var args: u8[>..] = [];
    var base: u8[>..] = [];
    format(args, "merge-base\x00", head, "\x00", commit);
    if !vcs::git_line(dir, args, base) {
        format(err, "No common ancestor between HEAD and '", target,
               "': Could not find a merge-base between commits ", head, " and ", commit);
        return false;
    }
    args.clear();
    format(args, "ls-tree\x00-z\x00", base, "\x00--\x00", vcs::basename(actual));
    var listing: u8[>..] = [];
    if vcs::git(dir, args, listing) {
        let entry_kind = if starts_with(listing, "040000 tree ") { "Tree" }
                         else if starts_with(listing, "120000 blob ") { "Link" }
                         else if starts_with(listing, "160000 commit ") { "Commit" } else { "" };
        if entry_kind.len > 0 {
            format(err, "entry at ", actual, " is not a file but a ", entry_kind);
            return false;
        }
        let tab = find(listing, "\t");
        if tab == 52 || tab == 76 {
            let hash = listing[12..tab];
            var ignored: u8[>..] = [];
            args.clear();
            format(args, "cat-file\x00-e\x00", hash);
            if !vcs::git(dir, args, ignored) {
                format(err, "An object with id ", hash, " could not be found");
                return false;
            }
        }
    }
    let attr = vcs::read_attributes(dir, vcs::basename(actual));
    if vcs::encoding_error(attr, err) { return false; }
    format(err, "Cannot read Git revision '", target, "'");
    false
}
