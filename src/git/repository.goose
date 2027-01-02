// Find and open repositories like gix::discover::upwards and
// gix::open::Options (gix 0.85), which Helix uses. In contrast to the git
// command, GIT_DIR, GIT_CEILING_DIRECTORIES and bare repositories do not
// take part. The other files of this directory read its content:
//
//   head(repo, name, id)                   refs.goose
//   commit_tree(repo, id, buffer)          commit.goose
//   tree_entry, tree_walk                  tree.goose
//   read_object(repo, id, out)             odb.goose
//   read_index(repo, index)                index.goose
//
// Nothing here writes to a repository.
namespace git;

import std;
import os;
import platform.linux;
import stdx.path;
import git.config;
import git.files;
import git.hash;
import git.odb;
import git.refs;
import git.store;

let POINTER_LIMIT = 65536;

// Read a file that contains one path. Return unix::ENOENT if it is missing.
fn read_pointer(dir: const u8[:], file: const u8[:], out: u8[>..]&) -> i64 {
    var name: u8[>..] = [];
    path::join(dir, file, name);
    if path::metadata(name).size > POINTER_LIMIT { return unix::EFBIG; }
    let status = read_all(name, out);
    if status < 0 { return status; }
    out.pop_n(out.len-trim_end(out).len);
    if out.len == 0 { unix::EIO } else { 0 }
}

// gix_discover::is_git for a directory: HEAD has to be a file, and the
// objects and references have to exist in the common directory.
fn repository_dir(dir: const u8[:], shared: const u8[:]) -> bool {
    var file: u8[>..] = [];
    var text: u8[>..] = [];
    path::join(dir, "HEAD", file);
    if read_all(file, text) < 0 { return false; }
    for name in ["objects", "refs"] {
        file.clear();
        path::join(shared, name, file);
        if !path::directory(file) { return false; }
    }
    true
}

// The directory that a .git file points to.
fn follow_git_file(file: const u8[:], out: u8[>..]&) -> bool {
    var text: u8[>..] = [];
    if path::metadata(file).size > POINTER_LIMIT || read_all(file, text) < 0 { return false; }
    let line = trim_end(text);
    if !starts_with(line, "gitdir: ") || line.len == 8 { return false; }
    path::join(path::parent(file), line[8..], out);
    true
}

// Check a candidate for .git. out becomes the git directory.
fn git_dir_at(candidate: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    let meta = path::metadata(candidate);
    if !meta.exists { return false; }
    let file = meta.mode & 0xf000 == 0x8000;
    if !file { out.append(candidate); } else if !follow_git_file(candidate, out) { return false; }
    var common: u8[>..] = [];
    let status = read_pointer(out, "commondir", common);
    // A damaged link matters only if it is a file that names the directory.
    if file && status < 0 && status != unix::ENOENT { return false; }
    if status < 0 {
        if !repository_dir(out, out) { return false; }
        if !file { return true; }
        var plain: u8[>..] = [];
        if !normalize_path(out, "", plain) { return false; }
        out.clear();
        out.append(plain);
        return true;
    }
    var gitdir: u8[>..] = [];
    if !file && read_pointer(out, "gitdir", gitdir) < 0 { return repository_dir(out, out); }
    var shared: u8[>..] = [];
    path::join(out, common, shared);
    repository_dir(out, shared)
}

// Search dir and its parents. dir is absolute. The search does not leave
// the file system it starts in.
fn discover_git_dir(dir: const u8[:], out: u8[>..]&) -> bool {
    var cursor: u8[>..] = [];
    if !normalize_path(dir, "", cursor) { return false; }
    let device = path::metadata(cursor).device;
    if !path::directory(cursor) { return false; }
    var candidate: u8[>..] = [];
    loop {
        if path::metadata(cursor).device != device { return false; }
        candidate.clear();
        if path::basename(cursor) == ".git" { candidate.append(cursor); } else { path::join(cursor, ".git", candidate); }
        if git_dir_at(candidate, out) { return true; }
        if cursor == "/" { return false; }
        cursor.pop_n(cursor.len-path::parent(cursor).len);
    }
}

fn close_repo(repo: Repo&) {
    repo.kept_text = 0;
    close_packs(repo);
    repo.object_dirs.clear();
    repo.git_dir.clear();
    repo.common_dir.clear();
    repo.work_dir.clear();
    repo.has_work_dir = false;
    repo.object_limit = 0;
    repo.ref_prefix.clear();
    repo.packed_refs.clear();
    repo.packed_loaded = false;
    repo.packed_sorted = false;
    repo.replace_base.clear();
}

// Locate the worktree. It stays unknown for a separate git directory
// without core.worktree, as in gix.
fn find_work_dir(repo: Repo&, config: Config&, layout: RepoFormat) -> bool {
    let linked = path::basename(path::parent(repo.git_dir)) == "worktrees";
    // gix takes a repository without core.bare for a bare one here.
    if layout.bare == Setting.Off {
        var chosen: u8[>..] = [];
        let found, ok = configured_worktree(config, repo.git_dir, chosen);
        if !ok { return false; }
        if found {
            repo.work_dir.clear();
            repo.work_dir.append(chosen);
            repo.has_work_dir = true;
        }
    } else if layout.bare == Setting.On && !linked { repo.has_work_dir = false; }
    if !repo.has_work_dir { repo.work_dir.clear(); }
    true
}

fn owned_by_user(name: const u8[:]) -> bool {
    let owner = path::metadata(name, false);
    if !owner.exists { return false; }
    if owner.uid == unix::hx_euid() { return true; }
    var sudo: u8[>..] = [];
    if !env("SUDO_UID", sudo) { return false; }
    let uid, ok = parse_uint(sudo);
    ok && uid as! i64 == owner.uid
}

fn apply_settings(repo: Repo&, config: Config&, trusted: bool) {
    let names, has_names = config_string(config, "gitoxide.core.refsNamespace");
    var scope: u8[>..] = [];
    format(scope, "refs/", names);
    if has_names && valid_ref_name(scope) {
        for part in split(names, '/') { format(repo.ref_prefix, "refs/namespaces/", part, "/"); }
    }
    let limit, has_limit = config_string(config, "gitoxide.objects.allocLimit");
    let n, ok = parse_integer(limit);
    repo.object_limit = if has_limit && ok { n } else { 0 };
    if !trusted && repo.object_limit == 0 {
        let reduced, has_reduced = config_string(config, "gitoxide.objects.allocLimitIfReducedTrust", true);
        let bytes, valid = parse_integer(reduced);
        repo.object_limit = if has_reduced && valid { bytes } else { 16 << 20 };
    }
    // gix 0.85 reads this setting the wrong way around: replacements apply
    // only where core.useReplaceRefs is off.
    let replace, has_replace = config_string(config, "core.useReplaceRefs", true);
    let enabled, valid = parse_boolean(replace);
    if has_replace && valid && !enabled {
        let base, has_base = config_string(config, "gitoxide.objects.replaceRefBase", true);
        repo.replace_base.append(if has_base { base } else { "refs/replace/" });
    }
}

// Open a git directory. trusted says whether its own configuration may
// name programs and files. Return false if the repository is not usable.
fn open_repo(repo: Repo&, config: Config&, git_dir: const u8[:], trusted: bool) -> bool {
    close_repo(repo);
    var found: u8[>..] = [];
    if !git_dir_at(git_dir, found) { return false; }
    repo.git_dir.append(found);
    var common: u8[>..] = [];
    let status = read_pointer(repo.git_dir, "commondir", common);
    if status < 0 && status != unix::ENOENT { return false; }
    if status < 0 { repo.common_dir.append(repo.git_dir); } else { path::join(repo.git_dir, common, repo.common_dir); }
    var link: u8[>..] = [];
    if status == 0 && read_pointer(repo.git_dir, "gitdir", link) == 0 {
        path::join(repo.git_dir, if path::basename(link) == ".git" { path::parent(link) } else { link[..] }, repo.work_dir);
        repo.has_work_dir = true;
    } else if path::basename(repo.git_dir) == ".git" {
        repo.work_dir.append(path::parent(repo.git_dir));
        repo.has_work_dir = true;
    }

    var branch: u8[>..] = [];
    var id = Id {};
    let _ = read_ref(repo, "HEAD", id, branch);
    var layout = RepoFormat {};
    if !load_config(config, repo.common_dir, found, branch, trusted, layout) { return false; }
    repo.id_size = if layout.sha256 { 32 } else { 20 };
    repo.bare = layout.bare == Setting.On;
    if !find_work_dir(repo, config, layout) { return false; }
    var safe = trusted;
    if !trusted || (repo.has_work_dir && !owned_by_user(repo.work_dir)) {
        let dir = if repo.has_work_dir { repo.work_dir[..] } else { repo.git_dir[..] };
        safe = safe_directory(config, dir);
        trust_safe_directories(config, dir);
    }
    apply_settings(repo, config, safe);
    repo.multi_pack = config_flag(config, "core.multiPackIndex", true);
    open_objects(repo)
}

// Open the repository that contains dir, an absolute path.
fn discover(repo: Repo&, config: Config&, dir: const u8[:], trusted: bool) -> bool {
    var git_dir: u8[>..] = [];
    discover_git_dir(dir, git_dir) && open_repo(repo, config, git_dir, trusted)
}
