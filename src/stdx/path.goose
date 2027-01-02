// helix-stdx/src/path.rs and env.rs, Linux path semantics.
namespace path;
import os;
import platform.linux;
import core.chars;

// std::path::Components retains a leading dot on relative paths.
// Repeated separators and interior dots disappear, while ".." remains
// a literal component. The caller handles the root separator.
fn next_component(file: const u8[:], at: i64&) -> i64 {
    while at < file.len {
        if file[at] == '/' { at++; continue; }
        let start = at;
        while at < file.len && file[at] != '/' { at++; }
        if start == 0 || file[start..at] != "." { return start; }
    }
    at
}

fn same_components(a: const u8[:], b: const u8[:]) -> bool {
    if a == b { return true; }
    if (a.len > 0 && a[0] == '/') != (b.len > 0 && b[0] == '/') { return false; }
    var i = 0;
    var j = 0;
    loop {
        let first = next_component(a, i);
        let second = next_component(b, j);
        if a[first..i] != b[second..j] { return false; }
        if first == i { return true; }
    }
}

// Path::parent is empty for a name like "file" or "file/.".
fn single_component(name: const u8[:]) -> bool {
    var at = 0;
    let first = next_component(name, at);
    let second = next_component(name, at);
    return first == 0 && second == at && name.len > 0 && name[0] != '/';
}

// PathBuf's BTreeMap order compares path components. A separator ends
// the component before any extension or suffix (a/b precedes a-z).
fn component_order(a: const u8[:], b: const u8[:]) -> i64 {
    for i in min(a.len, b.len) {
        if a[i] == b[i] { continue; }
        if a[i] == '/' { return -1; }
        if b[i] == '/' { return 1; }
        return (a[i] as i64) - b[i];
    }
    a.len - b.len
}

fn last_separator(name: const u8[:], sep: u8) -> i64 {
    for n in name.len {
        let i = name.len-1-n;
        if name[i] == sep { return i; }
    }
    return -1;
}

fn parent(name: const u8[:]) -> const u8[:] {
    var end = name.len;
    while end > 1 && name[end-1] == '/' { end -= 1; }
    let i = last_separator(name[..end], '/');
    if i < 0 { return "."; }
    return name[..max(1, i)];
}

fn basename(name: const u8[:]) -> const u8[:] {
    name[last_separator(name, '/')+1..]
}

fn extension(name: const u8[:]) -> const u8[:] {
    let file = basename(name);
    let dot = last_separator(file, '.');
    return if dot < 1 { "" } else { file[dot+1..] };
}

fn join(dir: const u8[:], name: const u8[:], out: u8[>..]&) {
    if name.len == 0 || name[0] != '/' {
        out.append(dir);
        if dir.len > 0 && dir[dir.len-1] != '/' { out.push('/'); }
    }
    out.append(name);
}

// std::env::home_dir. An unset or empty HOME falls back to the account's
// directory in /etc/passwd.
fn home_dir(out: u8[>..]&) -> bool {
    let at = out.len;
    if env("HOME", out) && out.len > at { return true; }
    var accounts: u8[>..] = [];
    if !load("/etc/passwd", accounts) { return false; }
    var user: u8[..24] = "";
    format(user, metadata("/proc/self").uid);
    for line in split(accounts, '\n') {
        var field = 0;
        var matches = false;
        for part in split(line, ':') {
            if field == 2 { matches = part == user; }
            if field == 5 && matches { out.append(part); return true; }
            field += 1;
        }
    }
    return false;
}

// etcetera's Xdg strategy ignores a base directory that isn't absolute.
fn base_dir(variable: const u8[:], default: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if env(variable, dir) && dir.len > 0 && dir[0] == '/' { out.append(dir); return true; }
    dir.clear();
    if !home_dir(dir) { return false; }
    join(dir, default, out);
    return true;
}

fn config_base(out: u8[>..]&) -> bool { base_dir("XDG_CONFIG_HOME", ".config", out) }

fn expand_tilde(name: const u8[:], out: u8[>..]&) {
    if (name == "~" || starts_with(name, "~/")) && home_dir(out) {
        // Path::components removes leading and trailing separators and
        // current-directory components from the remainder of the path.
        var start = 1;
        var end = name.len;
        while start < end {
            if name[start] == '/' { start += 1; }
            else if name[start] == '.' && (start+1 == end || name[start+1] == '/') { start += 1; }
            else { break; }
        }
        while end > start {
            if name[end-1] == '/' { end -= 1; }
            else if end >= start+2 && name[end-2..end] == "/." { end -= 2; }
            else { break; }
        }
        if out.len > 0 && out[out.len-1] != '/' { out.push('/'); }
        out.append(name[start..end]);
    } else { out.append(name); }
}

// helix-stdx/src/env.rs::current_working_dir. A shell may have entered
// a symlinked workspace. Accept its logical spelling only if it resolves
// to the actual cwd. Cache it so :pwd also works after directory removal.
var logical_cwd: u8[..4096] = "";

fn working_dir(out: u8[>..]&) -> bool {
    if logical_cwd.len == 0 {
        var physical: u8[>..] = [];
        if !unix::cwd(physical) { return false; }
        var pwd: u8[>..] = [];
        if env("PWD", pwd) && starts_with(pwd, "/") && pwd.len < 4096 &&
           same_file(metadata(pwd), metadata(".")) {
            while pwd.len > 1 && pwd[pwd.len-1] == '/' { let _ = pwd.pop(); }
            logical_cwd.append(pwd);
        } else { logical_cwd.append(physical); }
    }
    out.append(logical_cwd);
    return true;
}

// The command and argument parsers pass normalized absolute paths.
fn set_working_dir(dir: const u8[:]) -> i64 {
    if dir.len >= 4096 { return -36; }
    if !starts_with(dir, "/") { return -22; }
    let status = unix::hx_chdir(dir);
    if status < 0 { return status; }
    logical_cwd.clear();
    logical_cwd.append(dir);
    return 0;
}

// Preserve symlink identity when normalizing file arguments. The last
// component need not exist yet, for example when using :open on a new file.
fn canonicalize(name: const u8[:], out: u8[>..]&) -> bool {
    if name.len == 0 { return false; }
    var expanded: u8[>..] = [];
    expand_tilde(name, expanded);
    var full: u8[>..] = [];
    if expanded.len == 0 || expanded[0] != '/' {
        if !working_dir(full) { return false; }
        full.push('/');
    }
    full.append(expanded);
    var result: u8[>..] = [];
    for part in split(full, '/') {
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            let at = last_separator(result, '/');
            if at >= 0 { result.pop_n(result.len-at); }
            continue;
        }
        for b in part { if b == 0 { return false; } }
        result.push('/');
        result.append(part);
    }
    if result.len == 0 { result.push('/'); }
    if result.len >= 4096 { return false; }
    out.append(result);
    return true;
}

// Both inputs are normalized paths. A prefix ending inside a path
// component (such as /old in /old-sibling) never names a descendant.
fn in_tree(name: const u8[:], root: const u8[:], directory: bool = true) -> bool {
    if name == root { return true; }
    return directory && root.len > 0 && name.len > root.len && starts_with(name, root) &&
           (root == "/" || name[root.len] == '/');
}

fn relative(name: const u8[:], cwd: const u8[:]) -> const u8[:] {
    if cwd == "/" && starts_with(name, "/") && name.len > 1 { return name[1..]; }
    if cwd.len > 0 && name.len > cwd.len && starts_with(name, cwd) && name[cwd.len] == '/' {
        return name[cwd.len+1..];
    }
    return name;
}

fn fold_home_dir(name: const u8[:], buf: u8[>..]&) -> const u8[:] {
    var home: u8[>..] = [];
    if !home_dir(home) || !starts_with(home, "/") { return name; }
    while home.len > 1 && home[home.len-1] == '/' { let _ = home.pop(); }
    let rest = relative(name, home);
    if rest.len >= name.len && name != home { return name; }
    buf.clear();
    buf.append("~/");
    if name != home { buf.append(rest); }
    return buf[..];
}

// helix-stdx/src/path.rs::get_relative_path. Fold HOME only for display.
// Workspace checks, globs and LSP paths continue to use absolute paths
// or a plain relative suffix.
fn display(name: const u8[:], cwd: const u8[:], buf: u8[>..]&) -> const u8[:] {
    if !starts_with(name, "/") { return name; }
    if name == cwd { return ""; }
    let local = relative(name, cwd);
    if local.len < name.len { return local; }
    return fold_home_dir(name, buf);
}

// Writer children close inherited runtime descriptors, so create parents
// through the same Linux host as open and rename. Two concurrent :wa!
// jobs can both observe a missing directory before either creates it.
fn ensure_directory(dir: const u8[:]) -> i64 {
    if directory(dir) { return 0; }
    let status = unix::hx_mkdir(dir);
    if status == -17 && directory(dir) { return 0; }
    return status;
}

fn mkdir_all_result(dir: const u8[:]) -> i64 {
    if dir.len == 0 || directory(dir) { return 0; }
    for i in 1..dir.len {
        if dir[i] != '/' { continue; }
        let status = ensure_directory(dir[..i]);
        if status < 0 {
            // An existing non-directory blocks a deeper descendant.
            return if status == -17 { -20 } else { status };
        }
    }
    return ensure_directory(dir);
}

fn mkdir_all(dir: const u8[:]) -> bool { mkdir_all_result(dir) == 0 }

fn workspace(start: const u8[:], out: u8[>..]&) {
    let _ = workspace_info(start, out);
}

// Return whether a marker selected the directory. A project marker
// in the current directory and a fallback to cwd have different LSP URIs.
fn workspace_info(start: const u8[:], out: u8[>..]&) -> bool {
    var dir = start;
    var candidate: u8[>..] = [];
    loop {
        for marker in [".git", ".svn", ".jj", ".helix"] {
            candidate.clear();
            join(dir, marker, candidate);
            if metadata(candidate).exists { out.append(dir); return true; }
        }
        let up = parent(dir);
        if up == dir || up == "." { break; }
        dir = up;
    }
    out.append(start);
    false
}

// statx has the same layout on x64 and arm64.
struct Metadata {
    exists: bool = false,
    mode: i64 = 0,
    links: i64 = 0,
    uid: i64 = 0,
    gid: i64 = 0,
    inode: i64 = 0,
    device: i64 = 0,
    size: i64 = 0,
    mtime: i64 = 0,
}

fn number(data: const u8[:], start: i64, size: i64) -> i64 {
    var n = 0;
    for i in size { n = (n << 8) | data[start+size-i-1]; }
    return n;
}

fn metadata_result(name: const u8[:], follow: bool = true) -> Metadata, i64 {
    var data: u8[256] = [0;256];
    let status = unix::hx_stat(name, data[..], if follow { 0 } else { 256 });
    if status < 0 { return Metadata {}, status; }
    return stat_fields(data), 0;
}

// Like std::fs::canonicalize, let the kernel resolve every component
// of an existing path, including .. after a symlink. O_PATH avoids
// reading files, opening devices or waiting on named pipes.
fn physical(name: const u8[:], out: u8[>..]&, directory_only: bool = false) -> bool {
    let flags = if directory_only { 0x210000 } else { 0x200000 }; // O_PATH, optionally O_DIRECTORY
    let fd = unix::hx_open(name, flags, 0);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    var link: u8[>..] = [];
    format(link, "/proc/self/fd/", fd);
    var dir: u8[4096] = [0;4096];
    let len = unix::hx_readlink(link, dir[..]);
    if len <= 0 || len >= dir.len || dir[0] != '/' { return false; }
    out.append(dir[..len]);
    return true;
}

fn metadata(name: const u8[:], follow: bool = true) -> Metadata {
    let result, _ = metadata_result(name, follow);
    return result;
}

// Inspect an entry without following its final symlink.
fn metadata_at(fd: i64, name: const u8[:]) -> Metadata {
    var data: u8[256] = [0;256];
    if unix::hx_stat_at(name, data[..], fd, 256) != 0 { return Metadata {}; }
    return stat_fields(data);
}

fn descriptor(fd: i64) -> Metadata {
    var data: u8[256] = [0;256];
    if unix::hx_fstat(fd, data[..]) < 0 { return Metadata {}; }
    return stat_fields(data);
}

fn stat_fields(data: const u8[:]) -> Metadata {
    return Metadata {
        exists: true, mode: number(data, 28, 2), links: number(data, 16, 4),
        uid: number(data, 20, 4), gid: number(data, 24, 4), inode: number(data, 32, 8), device: number(data, 136, 8),
        size: number(data, 40, 8), mtime: number(data, 112, 8)*1000000000+number(data, 120, 4),
    };
}

fn same_file(a: Metadata, b: Metadata) -> bool {
    return a.exists && b.exists && a.device == b.device && a.inode == b.inode;
}

// statx follows a directory symlink just like Path::is_dir.
fn directory(name: const u8[:]) -> bool {
    directory(metadata(name))
}

fn directory(m: Metadata) -> bool { m.exists && (m.mode & 0xf000) == 0x4000 }

let UNEXPECTED_NUL = "file name contained an unexpected NUL byte";

// The Linux host returns negative errno values. Keep the error that
// failed the operation, including when a forced command creates parents.
fn os_error(out: u8[>..]&, status: i64) {
    let start = out.len;
    os_message(out, status);
    if out.len > start { out.push(' '); }
    format(out, "(os error ", -status, ")");
}

// The derived Debug output of std::io::Error. Opening a file that exists
// can return these kinds.
fn debug_os_error(out: u8[>..]&, status: i64) {
    let kind = if status == -1 || status == -13 { "PermissionDenied" }
               else if status == -2 { "NotFound" }
               else if status == -12 { "OutOfMemory" }
               else if status == -16 { "ResourceBusy" }
               else if status == -20 { "NotADirectory" }
               else if status == -22 { "InvalidInput" }
               else if status == -26 { "ExecutableFileBusy" }
               else if status == -27 { "FileTooLarge" }
               else if status == -40 { "FilesystemLoop" }
               else if status == -110 { "TimedOut" }
               else if status == -116 { "StaleNetworkFileHandle" }
               else { "Uncategorized" };
    format(out, "Os { code: ", -status, ", kind: ", kind, ", message: \"");
    os_message(out, status);
    out.append("\" }");
}

fn os_message(out: u8[>..]&, status: i64) {
    let names = [
        "Operation not permitted", "No such file or directory", "No such process",
        "Interrupted system call", "Input/output error", "No such device or address",
        "Argument list too long", "Exec format error", "Bad file descriptor", "No child processes",
        "Resource temporarily unavailable", "Cannot allocate memory", "Permission denied",
        "Bad address", "Block device required", "Device or resource busy", "File exists",
        "Invalid cross-device link", "No such device", "Not a directory", "Is a directory",
        "Invalid argument", "Too many open files in system", "Too many open files",
        "Inappropriate ioctl for device", "Text file busy", "File too large",
        "No space left on device", "Illegal seek", "Read-only file system", "Too many links",
        "Broken pipe", "Numerical argument out of domain", "Numerical result out of range",
        "Resource deadlock avoided", "File name too long", "No locks available",
        "Function not implemented", "Directory not empty", "Too many levels of symbolic links"
    ];
    let code = -status;
    if code >= 1 && code <= names.len { out.append(names[code-1]); }
    if code == 75 { out.append("Value too large for defined data type"); }
    if code == 95 { out.append("Operation not supported"); }
    if code == 110 { out.append("Connection timed out"); }
    if code == 111 { out.append("Connection refused"); }
    if code == 116 { out.append("Stale file handle"); }
    if code == 117 { out.append("Structure needs cleaning"); }
    if code == 121 { out.append("Remote I/O error"); }
    if code == 122 { out.append("Disk quota exceeded"); }
}

// The file functions of the standard library find a path only below a directory
// that wtime has granted. They refuse absolute symlinks: always when they
// rename or delete, and on AArch64 also when they read. Users keep their
// configuration behind such links, so use the kernel's own lookup instead.
fn load(name: const u8[:], out: u8[>..]&) -> bool { load_result(name, out) == 0 }

fn load_result(name: const u8[:], out: u8[>..]&) -> i64 {
    let fd = unix::hx_open(name, 0x80000, 0); // O_CLOEXEC. A pipe makes this wait.
    if fd < 0 { return fd; }
    let status = read_open(fd, out, unix::document_limit());
    let _ = unix::hx_close(fd);
    status
}

// Append what is left of an open file, unless OUT then exceeds the limit.
// Return zero or a negative Linux error, which leaves OUT as it was.
fn read_open(fd: i64, out: u8[>..]&, limit: i64) -> i64 {
    let start = out.len;
    var part: u8[65536] = [0;65536];
    loop {
        let n = unix::hx_read(part[..], fd);
        if n == 0 { return 0; }
        let fits = n <= limit-out.len;
        if n < 0 || !fits { out.pop_n(out.len-start); return if fits { n } else { -27 }; }
        out.append(part[..n]);
    }
}

// std::fs::read_to_string, with the text of its error.
fn read_text(name: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    let status = load_result(name, out);
    if status < 0 { os_error(err, status); return false; }
    if hx::valid_utf8(out) { return true; }
    out.clear();
    err.append("stream did not contain valid UTF-8");
    false
}

fn regular(name: const u8[:]) -> bool { regular(metadata(name)) }

fn regular(m: Metadata) -> bool { m.exists && (m.mode & 0xf000) == 0x8000 }

fn resolve_target(name: const u8[:], out: u8[>..]&) -> bool {
    var count = 0;
    return resolve_target(name, out, count);
}

fn resolve_target(name: const u8[:], out: u8[>..]&, count: i64&) -> bool {
    var current: u8[>..] = [];
    current.append(name);
    var link: u8[4096] = [0;4096];
    var target: u8[>..] = [];
    for depth in 41 {
        let n = unix::hx_readlink(current, link[..]);
        if n == -22 || n == -2 { count = depth; out.append(current); return true; }
        if n <= 0 || n >= link.len { return false; }
        target.clear();
        join(parent(current), link[..n], target);
        current.clear();
        current.append(target);
    }
    return false;
}
