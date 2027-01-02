// Compare the entries of the index with the files of a worktree, like
// gix-status 0.32. See LICENSE-gitoxide.
namespace git;

import std;
import binary;
import platform.linux;
import stdx.path;
import git.config;
import git.driver;
import git.files;
import git.filter;
import git.hash;
import git.ignore;
import git.index;
import git.mapping;
import git.store;
import git.tree;

let IO_FAILURE = "IO error while writing blob or reading file metadata or changing filetype";

// The settings that decide what counts as a change of an entry.
struct CheckOptions {
    executable: bool = true,
    symlinks: bool = true,
    ctime: bool = true,
    // Otherwise only times and sizes take part.
    owner: bool = true,
    nanoseconds: bool = false,
    device: bool = false,
    // Whether names that differ only in case are the same in the walk.
    fold: bool = false,
}

fn check_options(c: const Config&) -> CheckOptions {
    let stat, _ = config_string(c, "core.checkStat");
    CheckOptions {
        executable: config_flag(c, "core.fileMode", true),
        symlinks: config_flag(c, "core.symlinks", true),
        ctime: config_flag(c, "core.trustCTime", true),
        owner: stat != "minimal",
        nanoseconds: config_flag(c, "gitoxide.core.useNsec", false),
        device: config_flag(c, "gitoxide.core.useStdev", false),
        fold: config_flag(c, "core.ignoreCase", false),
    }
}

struct FileStat {
    mode: i64 = 0, device: u32 = 0, inode: u32 = 0, uid: u32 = 0, gid: u32 = 0, size: i64 = 0,
    ctime: IndexTime = IndexTime {}, mtime: IndexTime = IndexTime {},
}

fn stat_time(data: const u8[:], at: i64) -> IndexTime {
    IndexTime { seconds: binary::u64le(data, at) as! u32, nanoseconds: binary::u32le(data, at+8) }
}

// Inspect a name without following it. Return a negative Linux error.
fn stat_file(parent: i64, name: const u8[:], out: FileStat&) -> i64 {
    var data: u8[256] = [0;256];
    let status = unix::hx_stat_at(name, data[..], parent, 256);
    if status < 0 { return status; }
    // The index keeps the device in the layout of st_dev.
    let major = binary::u32le(data, 136) as i64;
    let minor = binary::u32le(data, 140) as i64;
    let device = (minor & 0xff) | ((major & 0xfff) << 8) | ((minor & ~0xff) << 12);
    out = FileStat {
        mode: binary::u16le(data, 28), device: device as! u32, inode: binary::u64le(data, 32) as! u32,
        uid: binary::u32le(data, 20), gid: binary::u32le(data, 24), size: binary::u64le(data, 40) as! i64,
        ctime: stat_time(data, 96), mtime: stat_time(data, 112),
    };
    0
}

// The directories from the root of a worktree to the current one. Each is
// opened below its parent, so a symlink never leads out of the worktree.
struct Step { fd: i64, length: i64 }

root struct Worktree {
    root: u8[>..] = [],
    dir: u8[>..] = [],
    steps: Step[>..] = [],
    // A directory that is not there, and the reason.
    missing: u8[>..] = [],
    status: i64 = 0,
    options: CheckOptions = CheckOptions {},
    // The name of an empty blob.
    empty: Id = Id {},
    data: u8[>..] = [],
    error: u8[>..] = [],
}

fn leave_worktree(w: Worktree&) {
    for step in w.steps { let _ = unix::hx_close(step.fd); }
    w.steps.clear();
    w.dir.clear();
    w.missing.clear();
}

// Unlike the directories below it, the root can be a symlink.
fn open_worktree(w: Worktree&, repo: Repo&, options: CheckOptions) -> bool {
    leave_worktree(w);
    w.root.clear();
    w.root.append(repo.work_dir);
    w.empty = blob_id("", repo.id_size);
    w.options = options;
    let fd = unix::hx_open(w.root, unix::O_PATH, 0);
    if fd < 0 { return false; }
    w.steps.push(Step { fd: fd, length: 0 });
    path::directory(path::descriptor(fd))
}

fn below(file: const u8[:], dir: const u8[:]) -> bool {
    dir.len == 0 || (file.len > dir.len && file[dir.len] == '/' && starts_with(file, dir))
}

// A damaged index can name files outside the worktree. gix fails there.
fn climbs(file: const u8[:]) -> bool {
    for part in split(file, '/') { if part == ".." { return true; } }
    false
}

// Make dir current and return its descriptor or a negative Linux error.
fn enter_directory(w: Worktree&, dir: const u8[:]) -> i64 {
    if dir == w.dir { return w.steps[w.steps.len-1].fd; }
    if w.missing.len > 0 && (dir == w.missing || below(dir, w.missing)) { return w.status; }
    while w.dir.len > 0 && dir != w.dir && !below(dir, w.dir) {
        let step = w.steps.pop();
        let _ = unix::hx_close(step.fd);
        w.dir.pop_n(w.dir.len-w.steps[w.steps.len-1].length);
    }
    while w.dir.len < dir.len {
        let start = if w.dir.len == 0 { 0 } else { w.dir.len+1 };
        let slash = index(dir[start..], '/');
        let end = if slash < 0 { dir.len } else { start+slash };
        let fd = if climbs(dir[start..end]) { unix::EIO } else { unix::hx_enter_at(dir[start..end], w.steps[w.steps.len-1].fd) };
        if fd < 0 {
            w.missing.clear();
            w.missing.append(dir[..end]);
            w.status = fd;
            return fd;
        }
        w.dir.append(dir[w.dir.len..end]);
        w.steps.push(Step { fd: fd, length: end });
    }
    w.steps[w.steps.len-1].fd
}

fn parent_dir(file: const u8[:]) -> const u8[:] { file[..max(0, path::last_separator(file, '/'))] }
fn file_name(file: const u8[:]) -> const u8[:] { file[path::last_separator(file, '/')+1..] }

// A path that ends at a missing, replaced or linked directory.
fn gone(status: i64) -> bool { status == unix::ENOENT || status == unix::ENOTDIR || status == unix::ELOOP }

fn unchanged(o: CheckOptions, e: IndexEntry, s: FileStat) -> bool {
    if e.mtime.seconds != s.mtime.seconds || e.size != s.size as! u32 { return false; }
    if o.ctime && e.ctime.seconds != s.ctime.seconds { return false; }
    if o.owner {
        if e.inode != s.inode || e.uid != s.uid || e.gid != s.gid || (o.device && e.device != s.device) { return false; }
        if o.nanoseconds && (e.mtime.nanoseconds != s.mtime.nanoseconds ||
                             (o.ctime && e.ctime.nanoseconds != s.ctime.nanoseconds)) { return false; }
    }
    true
}

enum Check { Same, Removed, Modified, Intent, Module, Failed }

enum ModeChange { None, Type, Executable }

// gix-index's Mode::change_to_match_fs, for anything but a directory. A
// symlink in the place of an executable is not a change of type.
fn mode_change(o: CheckOptions, mode: i64, found: i64) -> ModeChange {
    let kind = mode & MODE_TYPE;
    let file = found & MODE_TYPE == MODE_FILE;
    let link = found & MODE_TYPE == MODE_LINK;
    if kind == MODE_LINK { return if link || (!o.symlinks && file) { ModeChange.None } else { ModeChange.Type }; }
    if kind != MODE_FILE { return ModeChange.Type; }
    let executable = is_executable(mode);
    if !executable && !file { return ModeChange.Type; }
    if o.executable && executable != is_executable(found) { return ModeChange.Executable; }
    ModeChange.None
}

// Read the target of a symlink below an open directory.
fn read_link(parent: i64, name: const u8[:], out: u8[>..]&) -> bool {
    var text: u8[4096] = [0;4096];
    let n = unix::hx_readlink_at(name, text[..], parent);
    if n < 0 || n == text.len { return false; }
    out.append(text[..n]);
    true
}

fn raw(v: Conversion) -> bool { v.lines == Lines.Binary && !v.ident && v.codec == 0 && v.driver < 0 }

// Whether the conversion of a file can fail, which counts even if the
// content does not matter.
fn can_fail(f: const Filters&, v: Conversion) -> bool {
    v.codec != 0 || v.driver >= 0 || (f.options.safe == RoundTrip.Fail && v.lines != Lines.Binary)
}

// What decides whether files still are what the index and HEAD have. The
// two maps stand in for .gitattributes and .gitignore files that are missing.
struct Checkout {
    repo: Repo&,
    config: const Config&,
    index: Index&,
    work: Worktree&,
    filters: Filters&,
    attributes: AttributeStack&,
    blobs: BlobMap&,
    ignores: IgnoreStack&,
    skipped: BlobMap&,
}

// Clean the content of the worktree's data. Drivers of gix see the full path here.
fn clean_file(co: Checkout, v: Conversion, file: const u8[:], id: Id) -> bool {
    var name: u8[>..] = [];
    path::join(co.work.root, file, name);
    var reason: u8[>..] = [];
    to_git(co.filters, co.repo, v, name, id, co.work.data, reason)
}

// Name a file as it is. The name is null if it changes in the meantime.
fn raw_id(parent: i64, file: const u8[:], length: i64, size: i64) -> Id, bool {
    let fd = unix::hx_open_at(file_name(file), parent, 0);
    if fd < 0 { return Id {}, false; }
    let id, ok = file_id(fd, length, size);
    let _ = unix::hx_close(fd);
    return id, ok;
}

// Compare the content of a file with its blob.
fn compare_file(co: Checkout, parent: i64, file: const u8[:], id: Id, length: i64) -> Check {
    co.work.data.clear();
    let v, ok = conversion_at(co.filters, co.attributes, co.repo, co.blobs, file, co.work.error);
    if ok && raw(v) {
        let found, readable = raw_id(parent, file, length, co.repo.id_size);
        if !readable { return Check.Failed; }
        return if found == id { Check.Same } else { Check.Modified };
    }
    if !ok || read_all(file_name(file), co.work.data, false, parent) < 0 { return Check.Failed; }
    if !clean_file(co, v, file, id) { return Check.Failed; }
    if blob_id(co.work.data, co.repo.id_size) == id { Check.Same } else { Check.Modified }
}

// gix reads through a symlink that has replaced an executable: as many
// bytes as the link itself has, or everything if a filter applies. Look
// only at regular files of the same worktree. Another target counts as a
// change once its size shows that gix would be able to read it.
fn compare_linked(co: Checkout, file: const u8[:], id: Id, size: i64) -> Check {
    var name: u8[>..] = [];
    var target: u8[>..] = [];
    var root: u8[>..] = [];
    path::join(co.work.root, file, name);
    let v, ok = conversion_at(co.filters, co.attributes, co.repo, co.blobs, file, co.work.error);
    if !ok || !path::physical(name, target) || !path::physical(co.work.root, root) { return Check.Failed; }
    let meta = path::metadata(target, false);
    if path::directory(meta) || unix::hx_access(target, 4) < 0 || (raw(v) && meta.size < size) { return Check.Failed; }
    if meta.mode & MODE_TYPE != MODE_FILE || !below(target, root) { return Check.Modified; }
    co.work.data.clear();
    if read_all(target, co.work.data, false) < 0 || (raw(v) && co.work.data.len < size) { return Check.Failed; }
    if raw(v) { co.work.data.pop_n(co.work.data.len-size); }
    else if !clean_file(co, v, file, id) { return Check.Failed; }
    if blob_id(co.work.data, co.repo.id_size) == id { Check.Same } else { Check.Modified }
}

fn compare_link(co: Checkout, parent: i64, file: const u8[:], id: Id) -> Check {
    co.work.data.clear();
    if !read_link(parent, file_name(file), co.work.data) { return Check.Failed; }
    if blob_id(co.work.data, co.repo.id_size) == id { Check.Same } else { Check.Modified }
}

// Whether the file alone shows that it is what the index has. A file from the
// second in which the index was written can have changed since then without a
// sign of it.
fn settled(w: const Worktree&, e: IndexEntry, stat: FileStat, written: i64) -> bool {
    stat.mode & MODE_TYPE != MODE_TREE && mode_change(w.options, e.mode, stat.mode) == ModeChange.None &&
    unchanged(w.options, e, stat) && (e.size == 0 || e.id != w.empty) && written/1000000000 > e.mtime.seconds
}

fn compare_entry(co: Checkout, file: const u8[:], e: IndexEntry) -> Check {
    let parent = enter_directory(co.work, parent_dir(file));
    var stat = FileStat {};
    let status = if parent < 0 { parent } else if climbs(file_name(file)) { unix::EIO } else { stat_file(parent, file_name(file), stat) };
    if status < 0 { return if gone(status) { Check.Removed } else { Check.Failed }; }
    let found = stat.mode & MODE_TYPE;
    if found == MODE_TREE { return if e.mode & MODE_TYPE == MODE_COMMIT { Check.Module } else { Check.Removed }; }
    if e.flags & ENTRY_INTENT_TO_ADD != 0 { return Check.Intent; }
    let mode = mode_change(co.work.options, e.mode, stat.mode);
    if mode == ModeChange.Type { return Check.Modified; }
    if settled(co.work, e, stat, co.index.mtime) { return Check.Same; }
    // A size of zero can mean that Git wants the content to be compared.
    if e.size != stat.size && (e.size != 0 || e.id == co.work.empty) { return Check.Modified; }
    var result = Check.Same;
    if found != MODE_LINK { result = compare_file(co, parent, file, e.id, stat.size); }
    else if e.mode & MODE_TYPE == MODE_LINK { result = compare_link(co, parent, file, e.id); }
    else { result = compare_linked(co, file, e.id, stat.size); }
    if result == Check.Same && mode != ModeChange.None { Check.Modified } else { result }
}
