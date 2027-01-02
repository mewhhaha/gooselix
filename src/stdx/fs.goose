// helix-view/src/document.rs -- preserve a hard link's inode, follow a
// symlink, and atomically replace an ordinary file within its directory.
namespace disk;
import os;
import stdx.path;
import platform.linux;

// helix-stdx/src/faccess.rs::readonly. The mode bits do not stop a user
// with CAP_DAC_OVERRIDE, such as root.
fn readonly(name: const u8[:]) -> bool {
    let status = unix::hx_access(name,2);
    return status < 0 && status != -2;
}

fn same(a: path::Metadata, b: path::Metadata) -> bool {
    return (!a.exists && !b.exists) || (path::same_file(a,b) && a.mtime == b.mtime && a.size == b.size);
}

// Read into the destination region. Some regular files, including
// procfs entries, report a size of zero even when they have content.
fn open_error(name: const u8[:]) -> i64 {
    let fd = unix::hx_open(name,0x800,0);
    if fd < 0 { return fd; }
    let _ = unix::hx_close(fd);
    return 0;
}

fn read(name: const u8[:], meta: path::Metadata, data: u8[>..]&) -> bool {
    var start = 0;
    return read_prefixed(name,meta,data,start) { _ => } == 0;
}

// Copying what is there is several times faster than resize, which sets
// one byte at a time. The caller overwrites the new bytes.
fn extend(data: u8[>..]&, size: i64) {
    if data.len < 4096 { data.resize(min(size,4096),0); }
    while data.len < size { data.append(data[..min(data.len,size-data.len)]); }
    if data.len > size { data.pop_n(data.len-size); }
}

// Return zero, the error that stopped the read or EFBIG for a document
// over the size limit. F gets what has been read each time there is more.
fn read_prefixed<F>(name: const u8[:], meta: path::Metadata, data: u8[>..]&, start: i64&) -> i64 {
    let fd = unix::hx_open(name,0x800,0);
    if fd < 0 { return fd; }
    defer { let _ = unix::hx_close(fd); }
    if meta.size < 0 || meta.size > unix::document_limit() { return TOO_LARGE; }
    if start < 0 || start > unix::document_limit()-meta.size { return TOO_LARGE; }
    var pos: i64 = start;
    while pos < start+meta.size {
        // Read each part while the pages that it cleared are in the cache.
        if pos == data.len || pos == start { extend(data,min(start+meta.size,pos+READ_SIZE)); }
        let n = unix::hx_read(data[pos..],fd);
        if n < 0 { return n; }
        if n == 0 { data.pop_n(data.len-pos); return 0; }
        pos += n;
        F(data[start..pos]);
    }
    return read_extra(fd,data,start);
}

fn read_remaining(fd: i64, data: u8[>..]&) -> i64 {
    var start = 0;
    return read_extra(fd,data,start);
}

let TOO_LARGE = -27;
let READ_SIZE = 262144;

fn read_extra(fd: i64, data: u8[>..]&, start: i64&) -> i64 {
    let limit = unix::document_limit();
    var extra: u8[32768] = [0;32768];
    loop {
        let n = unix::hx_read(extra[..],fd);
        if n <= 0 { return n; }
        // A regular file can grow between stat and read. Reclaim
        // optional front space before rejecting any of the new bytes.
        if n > limit-data.len {
            if n > limit-(data.len-start) { return TOO_LARGE; }
            data[..data.len-start].move_from(data[start..]);
            data.pop_n(start);
            start = 0;
        }
        data.append(extra[..n]);
    }
}

fn sync(fd: i64, in_place: bool) -> i64 {
    let code = unix::hx_fsync(fd);
    return if in_place && code == -95 { 0 } else { code }; // EOPNOTSUPP
}

fn write(fd: i64, data: const u8[:]) -> i64 {
    var at = 0;
    while at < data.len {
        let n = unix::hx_write(data[at..],fd);
        if n < 0 { return n; }
        if n == 0 { return -5; } // EIO
        at += n;
    }
    return 0;
}

fn temporary(name: const u8[:], suffix: const u8[:], tmp: u8[>..]&) -> i64 {
    for retry in 64 {
        tmp.clear();
        format(tmp,path::parent(name),"/.gooselix-",unix::hx_pid(),"-",clock_ns(),"-",retry,suffix);
        // O_RDWR | O_CREAT | O_EXCL, private until the write completes.
        let fd = unix::hx_open(tmp,194,384);
        if fd != -17 { return fd; }
    }
    return -17;
}

fn discard(tmp: const u8[:], expected: path::Metadata) {
    if path::same_file(expected,path::metadata(tmp,false)) { let _ = unix::hx_unlink(tmp); }
}

// helix-stdx/src/faccess.rs::copy_metadata. If we cannot restore the old
// group, the new group gets only the permissions granted to everyone.
fn copy_metadata(fd: i64, original: path::Metadata, temp: path::Metadata) -> i64 {
    var mode = original.mode & 0x1ff;
    if original.exists && original.gid != temp.gid && unix::hx_fchgrp(fd,original.gid) != 0 {
        mode = (mode & 0x1c7) | ((mode & 7) << 3);
    }
    return unix::hx_fchmod(fd,mode);
}

fn replace(name: const u8[:], data: const u8[:], meta: path::Metadata, err: u8[>..]&) -> bool {
    var tmp: u8[>..] = [];
    let fd = temporary(name,"",tmp);
    if fd < 0 {
        path::os_error(err,fd);
        format(err," at path \"",tmp,"\"");
        return false;
    }
    let temp = path::descriptor(fd);
    var status = write(fd,data);
    if status == 0 { status = copy_metadata(fd,meta,temp); }
    if status == 0 { status = sync(fd,false); }
    let closed = unix::hx_close(fd);
    if status == 0 { status = closed; }
    let current = path::metadata(name,false);
    if status == 0 && (!same(meta,current) || meta.links != current.links) {
        err.append(EXTERNAL_CHANGE);
    } else {
        if status == 0 { status = unix::hx_replace(tmp,name); }
        if status == 0 { return true; }
        path::os_error(err,status);
    }
    discard(tmp,temp);
    return false;
}

// A private file for the editor's own records. It replaces what was there in
// one step, also where that is a symlink.
fn store(name: const u8[:], data: const u8[:]) -> bool {
    var tmp: u8[>..] = [];
    let fd = temporary(name,"",tmp);
    if fd < 0 { return false; }
    var status = write(fd,data);
    if status == 0 { status = sync(fd,false); }
    let closed = unix::hx_close(fd);
    if status == 0 { status = closed; }
    if status == 0 { status = unix::hx_replace(tmp,name); }
    if status == 0 { return true; }
    let _ = unix::hx_unlink(tmp);
    return false;
}

fn copy_bytes(source: i64, dest: i64) -> i64 {
    var chunk: u8[65536] = [0;65536];
    loop {
        let n = unix::hx_read(chunk[..],source);
        if n <= 0 { return n; }
        let status = write(dest,chunk[..n]);
        if status < 0 { return status; }
    }
}

fn restore(source: i64, fd: i64) -> i64 {
    var status = unix::hx_rewind(source);
    if status == 0 { status = unix::hx_rewind(fd); }
    if status == 0 { status = unix::hx_ftruncate(fd,0); }
    if status == 0 { status = copy_bytes(source,fd); }
    return if status == 0 { sync(fd,true) } else { status };
}

fn matches_open(fd: i64, name: const u8[:], meta: path::Metadata) -> bool {
    return same(meta,path::descriptor(fd)) && same(meta,path::metadata(name,false));
}

fn in_place(name: const u8[:], data: const u8[:], meta: path::Metadata,
            backup: bool, err: u8[>..]&) -> bool {
    // Open the target without truncation. Back up hard links and indirect
    // symlinks in bounded chunks and restore through the same descriptor.
    let fd = unix::hx_open(name,if backup { 0x20802 } else { 0x20801 },0);
    if fd < 0 { path::os_error(err,fd); return false; }
    var tmp: u8[>..] = [];
    var copy = -1;
    var saved = path::Metadata {};
    var keep = false;
    var closed = false;
    defer {
        if !closed { let _ = unix::hx_close(fd); }
        if copy >= 0 {
            let _ = unix::hx_close(copy);
            if !keep { discard(tmp,saved); }
        }
    }
    if !matches_open(fd,name,meta) { err.append(EXTERNAL_CHANGE); return false; }
    if backup {
        copy = temporary(name,".bck",tmp);
        var status = min(copy,0);
        if copy >= 0 {
            saved = path::descriptor(copy);
            status = copy_bytes(fd,copy);
        }
        if status == 0 { status = sync(copy,true); }
        if status == 0 { status = unix::hx_rewind(fd); }
        if status < 0 { path::os_error(err,status); return false; }
    }
    if !matches_open(fd,name,meta) { err.append(EXTERNAL_CHANGE); return false; }
    var status = unix::hx_ftruncate(fd,0);
    if status == 0 { status = write(fd,data); }
    if status == 0 { status = sync(fd,true); }
    if status == 0 {
        closed = true;
        status = unix::hx_close(fd);
        if status == 0 { return true; }
    }
    path::os_error(err,status);
    if backup && (closed || restore(copy,fd) < 0) {
        keep = true;
        format(err,". Original backed up at ",tmp);
    }
    return false;
}

let MISSING_PARENT = "can't save file, parent directory does not exist (use :w! to create it)";
let DIRECTORY = "Is a directory (os error 21)";
let EXTERNAL_CHANGE = "file modified by an external process, use :w! to overwrite";

// Helix compares modification times. If the previous contents are known,
// any other difference in the file also counts as an external change.
fn changed(meta: path::Metadata, expected: path::Metadata) -> bool {
    if !meta.exists { return false; }
    return if expected.exists { !same(meta,expected) } else { meta.mtime > expected.mtime };
}

// Why Helix would not replace this destination, in the order of its checks.
fn refusal(name: const u8[:], meta: path::Metadata, expected: path::Metadata, force: bool) -> const u8[:] {
    if !force && changed(meta,expected) { return EXTERNAL_CHANGE; }
    if readonly(name) { return "Path is read only"; }
    return if path::directory(meta) { DIRECTORY } else { "" };
}

// Devices and pipes are written in place. There is nothing to back up.
fn special(name: const u8[:], data: const u8[:], err: u8[>..]&) -> bool {
    let fd = unix::hx_open(name,0x80241,438); // O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC
    if fd < 0 { path::os_error(err,fd); return false; }
    var status = write(fd,data);
    if status == 0 { status = sync(fd,true); }
    let closed = unix::hx_close(fd);
    if status == 0 { status = closed; }
    if status < 0 { path::os_error(err,status); }
    return status == 0;
}

fn write_new(name: const u8[:], data: const u8[:], err: u8[>..]&) -> bool {
    let fd = unix::hx_open(name,193,438);
    if fd < 0 { path::os_error(err,fd); return false; }
    let created = path::descriptor(fd);
    var status = write(fd,data);
    if status == 0 { status = sync(fd,true); }
    let closed = unix::hx_close(fd);
    if status == 0 { status = closed; }
    if status == 0 { return true; }
    path::os_error(err,status);
    discard(name,created);
    return false;
}

fn save(name: const u8[:], data: const u8[:], expected: path::Metadata,
        force: bool, atomic: bool, err: u8[>..]&) -> bool {
    var target: u8[>..] = [];
    var depth = 0;
    if !path::resolve_target(name,target,depth) {
        // The parent check precedes writability. If lookup fails on
        // the final component, Helix checks access before opening it.
        let parent,status = path::metadata_result(path::parent(name));
        if !parent.exists && status != -2 {
            if force { path::os_error(err,status); }
            else { err.append(MISSING_PARENT); }
        } else {
            if readonly(name) { err.append("Path is read only"); }
            else { err.append("Cannot resolve file path"); }
        }
        return false;
    }
    // Helix looks for the directory of the link, not of its target.
    let dir = path::parent(name);
    if !path::directory(dir) {
        if !force { err.append(MISSING_PARENT); return false; }
        let rc = path::mkdir_all_result(dir);
        if rc < 0 { path::os_error(err,rc); return false; }
    }
    let meta = path::metadata(target);
    let reason = refusal(target,meta,expected,force);
    if reason.len > 0 { err.append(reason); return false; }
    if meta.exists && !path::regular(meta) { return special(target,data,err); }
    if !meta.exists { return write_new(target,data,err); }
    if atomic && meta.links == 1 && depth <= 1 { return replace(target,data,meta,err); }
    return in_place(target,data,meta,atomic,err);
}

// LSP CreateFile has a distinct lifecycle. The new empty file exists
// immediately, while any following text edits remain in the editor.
fn create_empty(file: const u8[:], overwrite: bool) -> i64 {
    // O_WRONLY | O_CREAT | O_NONBLOCK | O_CLOEXEC, then O_TRUNC or O_EXCL.
    let fd = unix::hx_open(file,0x80841 | (if overwrite { 0x200 } else { 0x80 }),438);
    if fd < 0 { return fd; }
    return unix::hx_close(fd);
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
