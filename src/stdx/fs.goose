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
    return (!a.exists && !b.exists) || (path::same_file(a,b) && a.mtime == b.mtime && a.size == b.size);
}

// Read into the destination region. Some regular files, including
// procfs entries, report a size of zero even when they have content.
fn read(name: const u8[:], meta: path::Metadata, data: u8[>..]&) -> bool {
    var start = 0;
    return read_prefixed(name,meta,data,start);
}

fn read_prefixed(name: const u8[:], meta: path::Metadata, data: u8[>..]&, start: i64&) -> bool {
    let fd = unix::hx_open(name,0x800,0);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    if meta.size < 0 || meta.size > unix::document_limit() { return false; }
    if start < 0 || start > unix::document_limit()-meta.size { return false; }
    data.resize(start+meta.size,0);
    var pos: i64 = start;
    while pos < data.len {
        let n = unix::hx_read(data[pos..],fd);
        if n < 0 { return false; }
        if n == 0 { data.pop_n(data.len-pos); return true; }
        pos += n;
    }
    return read_extra(fd,data,start);
}

fn read_remaining(fd: i64, data: u8[>..]&) -> bool {
    var start = 0;
    return read_extra(fd,data,start);
}

fn read_extra(fd: i64, data: u8[>..]&, start: i64&) -> bool {
    let limit = unix::document_limit();
    var extra: u8[32768] = [0;32768];
    loop {
        let n = unix::hx_read(extra[..],fd);
        if n <= 0 { return n == 0; }
        // A regular file can grow between stat and read. Reclaim
        // optional front space before rejecting any of the new bytes.
        if n > limit-data.len {
            if n > limit-(data.len-start) { return false; }
            data[..data.len-start].move_from(data[start..]);
            data.pop_n(start);
            start = 0;
        }
        data.append(extra[..n]);
    }
}

fn synced(fd: i64, in_place: bool) -> bool {
    let code = unix::hx_fsync(fd);
    return code == 0 || (in_place && code == -95); // EOPNOTSUPP
}

fn temporary(name: const u8[:], suffix: const u8[:], tmp: u8[>..]&) -> i64 {
    for retry in 64 {
        tmp.clear();
        format(tmp,path::parent(name),"/.gooselix-",unix::hx_pid(),"-",clock_ns(),"-",retry,suffix);
        // O_RDWR | O_CREAT | O_EXCL, private until the write completes.
        let fd = unix::hx_open(tmp,194,384);
        if fd != -17 { return fd; }
    }
    return -1;
}

fn discard(tmp: const u8[:], expected: path::Metadata) {
    if path::same_file(expected,path::metadata(tmp,false)) { let _ = unix::hx_unlink(tmp); }
}

// helix-stdx/src/faccess.rs::copy_metadata. If we cannot restore the old
// group, the new group gets only the permissions granted to everyone.
fn copy_metadata(fd: i64, original: path::Metadata, temp: path::Metadata) -> bool {
    var mode = original.mode & 0x1ff;
    if original.exists && original.gid != temp.gid && unix::hx_fchgrp(fd,original.gid) != 0 {
        mode = (mode & 0x1c7) | ((mode & 7) << 3);
    }
    return unix::hx_fchmod(fd,mode) == 0;
}

fn replace(name: const u8[:], data: const u8[:], meta: path::Metadata) -> bool {
    var tmp: u8[>..] = [];
    let fd = temporary(name,"",tmp);
    if fd < 0 { return false; }
    let temp = path::descriptor(fd);
    let ok = temp.exists && unix::write_all(fd,data) && copy_metadata(fd,meta,temp) && synced(fd,false);
    let closed = unix::hx_close(fd);
    let current = path::metadata(name,false);
    if !ok || closed != 0 || !same(meta,current) || meta.links != current.links ||
       !path::same_file(temp,path::metadata(tmp,false)) || unix::hx_replace(tmp,name) != 0 {
        discard(tmp,temp);
        return false;
    }
    return true;
}

fn copy_bytes(source: i64, dest: i64) -> bool {
    var chunk: u8[65536] = [0;65536];
    loop {
        let n = unix::hx_read(chunk[..],source);
        if n <= 0 { return n == 0; }
        if !unix::write_all(dest,chunk[..n]) { return false; }
    }
}

fn matches_open(fd: i64, name: const u8[:], meta: path::Metadata) -> bool {
    return same(meta,path::descriptor(fd)) && same(meta,path::metadata(name,false));
}

fn in_place(name: const u8[:], data: const u8[:], meta: path::Metadata,
            backup: bool, err: u8[>..]&) -> bool {
    // Open the target without truncation. Back up hard links and indirect
    // symlinks in bounded chunks and restore through the same descriptor.
    let fd = unix::hx_open(name,if backup { 0x20802 } else { 0x20801 },0);
    if fd < 0 { return false; }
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
    if !matches_open(fd,name,meta) { return false; }
    if backup {
        copy = temporary(name,".bck",tmp);
        if copy >= 0 { saved = path::descriptor(copy); }
        if !saved.exists || !copy_bytes(fd,copy) || !synced(copy,true) || unix::hx_rewind(fd) != 0 {
            err.append("Could not back up file before writing");
            return false;
        }
    }
    if !matches_open(fd,name,meta) || unix::hx_ftruncate(fd,0) != 0 { return false; }
    if unix::write_all(fd,data) && synced(fd,true) {
        closed = true;
        if unix::hx_close(fd) == 0 { return true; }
    }
    if backup && (closed || unix::hx_rewind(copy) != 0 || unix::hx_rewind(fd) != 0 ||
                  unix::hx_ftruncate(fd,0) != 0 || !copy_bytes(copy,fd) || !synced(fd,true)) {
        keep = true;
        format(err,"Write failed. Original backed up at ",tmp);
    }
    return false;
}

let MISSING_PARENT = "can't save file, parent directory does not exist (use :w! to create it)";
let EXTERNAL_CHANGE = "file modified by an external process, use :w! to overwrite";

// Helix compares modification times. If the previous contents are known,
// any other difference in the file also counts as an external change.
fn changed(meta: path::Metadata, expected: path::Metadata) -> bool {
    if expected.exists { return !same(meta,expected); }
    return meta.exists && meta.mtime > expected.mtime;
}

// Why Helix would not replace this destination, in the order of its checks.
fn refusal(name: const u8[:], meta: path::Metadata, expected: path::Metadata, force: bool) -> const u8[:] {
    if !force && changed(meta,expected) { return EXTERNAL_CHANGE; }
    if readonly(name,meta) { return "Path is read only"; }
    return if path::directory(meta) { "Is a directory (os error 21)" } else { "" };
}

// Devices and pipes are written in place. There is nothing to back up.
fn special(name: const u8[:], data: const u8[:], err: u8[>..]&) -> bool {
    let fd = unix::hx_open(name,0x80241,438); // O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC
    if fd < 0 { path::os_error(err,fd); return false; }
    var status = 0;
    var at = 0;
    while at < data.len && status >= 0 {
        status = unix::hx_write(data[at..],fd);
        at += max(0,status);
    }
    if status >= 0 { status = unix::hx_fsync(fd); }
    if status == -95 { status = 0; } // EOPNOTSUPP
    let closed = unix::hx_close(fd);
    if status == 0 { status = closed; }
    if status < 0 { path::os_error(err,status); }
    return status == 0;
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
            let access = unix::hx_access(name,2);
            if access < 0 && access != -2 { err.append("Path is read only"); }
            else { err.append("Cannot resolve file path"); }
        }
        return false;
    }
    let dir = path::parent(target);
    if !path::directory(dir) {
        if !force { err.append(MISSING_PARENT); return false; }
        let rc = path::mkdir_all_result(dir);
        if rc < 0 { path::os_error(err,rc); return false; }
    }
    let meta = path::metadata(target);
    let reason = refusal(target,meta,expected,force);
    if reason.len > 0 { err.append(reason); return false; }
    if meta.exists && !path::regular(meta) { return special(target,data,err); }
    if !meta.exists {
        let fd = unix::hx_open(target,193,438);
        if fd >= 0 {
            let created = path::descriptor(fd);
            let ok = unix::write_all(fd,data) && synced(fd,true);
            if unix::hx_close(fd) == 0 && ok { return true; }
            discard(target,created);
        }
    } else if atomic && meta.links == 1 && depth <= 1 {
        if replace(target,data,meta) { return true; }
    } else {
        if in_place(target,data,meta,atomic,err) { return true; }
        if err.len > 0 { return false; }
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
    let ok = matches_open(existing,file,before) && unix::hx_ftruncate(existing,0) == 0;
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
