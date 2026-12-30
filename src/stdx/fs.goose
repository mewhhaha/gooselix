// helix-view/src/document.rs -- preserve a hard link's inode, follow a
// symlink, and atomically replace an ordinary file within its directory.
namespace disk;
import os;
import stdx.path;
import platform.linux;

fn readonly(name: const u8[:], meta: path::Metadata) -> bool {
    return meta.exists && ((meta.mode & 0x92) == 0 || unix::hx_access(name,2) < 0);
}

fn same(a: path::Metadata, b: path::Metadata) -> bool {
    return a.exists == b.exists && a.inode == b.inode && a.mtime == b.mtime && a.size == b.size;
}

// Read into the destination region. Some regular files, including
// procfs entries, report a size of zero even when they have content.
fn read(name: const u8[:], meta: path::Metadata, data: u8[>..]&) -> bool {
    let fd = unix::hx_open(name,0x800,0);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    if meta.size < 0 || meta.size > unix::document_limit() { return false; }
    data.resize(meta.size,0);
    var pos = 0;
    while pos < data.len {
        let n = unix::hx_read(data[pos..],fd);
        if n < 0 { return false; }
        if n == 0 { data.pop_n(data.len-pos); return true; }
        pos += n;
    }
    return read_remaining(fd,data);
}

fn read_remaining(fd: i64, data: u8[>..]&) -> bool {
    let limit = unix::document_limit();
    var extra: u8[32768] = [0;32768];
    loop {
        let n = unix::hx_read(extra[..],fd);
        if n <= 0 { return n == 0; }
        if n > limit-data.len { return false; }
        data.append(extra[..n]);
    }
}

fn write_fd(fd: i64, data: const u8[:]) -> bool {
    if fd < 0 { return false; }
    let complete = unix::write_all(fd,data) && unix::hx_fsync(fd) == 0;
    let closed = unix::hx_close(fd);
    return complete && closed == 0;
}

fn replace(name: const u8[:], data: const u8[:], meta: path::Metadata) -> bool {
    var tmp: u8[>..] = [];
    let dir = path::parent(name);
    var fd = -1;
    for retry in 64 {
        tmp.clear();
        format(tmp,dir,"/.gooselix-",unix::hx_pid(),"-",clock_ns(),"-",retry);
        // O_WRONLY | O_CREAT | O_EXCL. Never follow an existing file here.
        fd = unix::hx_open(tmp,193,384);
        if fd != -17 { break; }
    }
    if fd < 0 { return false; }
    if unix::hx_fchmod(fd,meta.mode) != 0 {
        let _ = unix::hx_close(fd);
        let _ = delete_file(tmp);
        return false;
    }
    if !write_fd(fd,data) || !same(meta,path::metadata(name)) || !rename_file(tmp,name) {
        let _ = delete_file(tmp);
        return false;
    }
    return true;
}

fn save(name: const u8[:], data: const u8[:], expected: path::Metadata,
        force: bool, atomic: bool, err: u8[>..]&) -> bool {
    var target: u8[>..] = [];
    if !path::resolve_target(name,target) {
        err.append("Cannot resolve file path");
        return false;
    }
    let dir = path::parent(target);
    if !is_dir(dir) && (!force || !path::mkdir_all(dir)) {
        err.append("can't save file, parent directory does not exist (use :w! to create it)");
        return false;
    }
    let meta = path::metadata(target);
    if meta.exists && !path::regular(meta) {
        err.append("Path must be a regular file");
        return false;
    }
    if readonly(target,meta) { err.append("Path is read only"); return false; }
    if !force && meta.exists && !same(meta,expected) {
        err.append("file modified by an external process, use :w! to overwrite");
        return false;
    }
    if !meta.exists {
        let fd = unix::hx_open(target,193,438);
        if write_fd(fd,data) { return true; }
        if fd >= 0 { let _ = delete_file(target); }
    } else if atomic && meta.links == 1 {
        if replace(target,data,meta) { return true; }
    } else {
        var before: u8[>..] = [];
        if atomic && !read_file(target,before) {
            err.append("Could not back up file before writing");
            return false;
        }
        // Open without truncation. Verify the metadata again before writing.
        let fd = unix::hx_open(target,0x20001,0);
        if fd >= 0 {
            if !same(meta,path::metadata(target)) || unix::hx_ftruncate(fd,0) != 0 {
                let _ = unix::hx_close(fd);
            } else {
                if write_fd(fd,data) { return true; }
                if atomic && !write_file(target,before) {
                    err.append("Write failed and the original could not be restored");
                    return false;
                }
            }
        }
    }
    format(err,"Failed to write ",name);
    return false;
}

// LSP CreateFile has a distinct lifecycle. The new empty file exists
// immediately, while any following text edits remain in the editor.
fn create_empty(file: const u8[:], overwrite: bool) -> bool, bool {
    if !path::mkdir_all(path::parent(file)) { return false,false; }
    // O_EXCL and O_NOFOLLOW reject existing links, including dangling ones.
    let fd = unix::hx_open(file,0x200c1,438);
    if fd >= 0 { return unix::hx_close(fd) == 0,false; }
    if fd != -17 || !overwrite { return false,false; }
    let before = path::metadata(file,false);
    if !path::regular(before) { return false,false; }
    let existing = unix::hx_open(file,0x20801,0);
    if existing < 0 { return false,false; }
    let ok = same(before,path::metadata(file,false)) && unix::hx_ftruncate(existing,0) == 0;
    return unix::hx_close(existing) == 0 && ok,true;
}

// Bounded reads for previews. wtime's standalone host supplies ordinary
// whole-file reads. The editor host also supports streaming from an fd.
fn prefix(name: const u8[:], limit: i64, data: u8[>..]&) -> bool {
    let fd = unix::hx_open(name,0,0);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    var buf: u8[32768] = [0;32768];
    var left = limit;
    while left > 0 {
        let n = unix::hx_read(buf[..min(left,buf.len)],fd);
        if n <= 0 { return n == 0; }
        data.append(buf[..n]);
        left -= n;
    }
    return true;
}
