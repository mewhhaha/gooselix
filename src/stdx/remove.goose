// helix-view/src/editor.rs::delete_path. Traverse with a descriptor for
// each parent and the original bytes of each Linux directory entry. No
// dependence on UTF-8, line delimiters, PATH_MAX below the root, or d_type.
namespace disk;

import platform.linux;
import stdx.path;

let DIRECTORY_BATCH: i64 = 4096;

struct Removal {
    fd: i64, meta: path::Metadata, name: u8[..256] = [],
    offset: i64 = 0, end: i64 = 0,
}

fn matches_entry(parent: i64, name: const u8[:], old: path::Metadata) -> bool {
    var bytes: u8[256] = [0;256];
    if unix::hx_stat_at(name,bytes[..],parent,256) != 0 { return false; }
    let entry = path::stat_fields(bytes[..]);
    return path::same_file(old,entry) && ((old.mode ^ entry.mode) & 0xf000) == 0;
}

// linux_dirent64 contains two 64-bit values, a 16-bit record length,
// a type and the NUL-terminated name. Padding is not part of the name.
fn next_entry(data: const u8[:], offset: i64&) -> const u8[:] {
    let a = offset;
    if data.len-a < 20 { return ""; }
    let bytes = path::number(data,a+16,2);
    if bytes < 20 || data.len-a < bytes { return ""; }
    offset += bytes;
    var end = a+19;
    while end < offset && data[end] != 0 { end += 1; }
    if end == offset || end-a-19 > 255 { return ""; }
    return data[a+19..end];
}

// d_type is a display hint for clients such as path completion. A filesystem
// can return DT_UNKNOWN. Removal always checks the actual descriptor.
const DT_UNKNOWN: u8 = 0;
const DT_DIR: u8 = 4;
const DT_REG: u8 = 8;
const DT_LNK: u8 = 10;

fn every_entry_at<F>(name: const u8[:], expected: path::Metadata) -> bool {
    let fd = unix::hx_opendir_at(name,-100);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    if !path::same_file(expected,path::descriptor(fd)) { return false; }
    var data: u8[4096] = [0;4096];
    loop {
        let n = unix::hx_getdents(data[..],fd);
        if n <= 0 { return n == 0; }
        var offset = 0;
        while offset < n {
            let record = offset;
            let item = next_entry(data[..n],offset);
            if item.len == 0 || (item != "." && item != ".." && !F(fd,item,data[record+18])) { return false; }
        }
    }
}

fn every_entry_with_type<F>(name: const u8[:], expected: path::Metadata) -> bool {
    every_entry_at(name,expected) { fd,item,kind => F(item,kind) }
}

fn every_entry<F>(name: const u8[:], expected: path::Metadata) -> bool {
    every_entry_with_type(name,expected) { item,kind => F(item) }
}

fn empty_directory(name: const u8[:], expected: path::Metadata) -> bool {
    every_entry(name,expected) { item => false }
}

fn close_directories(stack: const Removal[:]) {
    for &frame in stack { let _ = unix::hx_close(frame.fd); }
}

fn remove_path(file: const u8[:], old: path::Metadata, recurse: bool) -> bool {
    let name = path::basename(file);
    if name.len == 0 || name.len > 255 || name == "." || name == ".." { return false; }
    // O_PATH. An ordinary unlink only needs search permission on the parent.
    let parent = unix::hx_open(path::parent(file),0x200000,0);
    if parent < 0 { return false; }
    defer { let _ = unix::hx_close(parent); }
    if !matches_entry(parent,name,old) { return false; }
    if (old.mode & 0xf000) != 0x4000 { return unix::hx_unlink_at(name,parent,0) == 0; }
    if !recurse { return unix::hx_unlink_at(name,parent,1) == 0; }

    let root = unix::hx_opendir_at(name,parent);
    if root < 0 { return false; }
    var stack: Removal[>..] = [];
    var first = Removal { fd:root, meta:old };
    first.name.append(name);
    stack.push(first);
    defer { close_directories(stack); }
    if !path::same_file(old,path::descriptor(root)) { return false; }
    var records: u8[>..] = [];
    while stack.len > 0 {
        let i = stack.len-1;
        let fd = stack[i].fd;
        let base = i*DIRECTORY_BATCH;
        if stack[i].offset == stack[i].end {
            if base+DIRECTORY_BATCH > unix::document_limit() { return false; }
            if records.len < base+DIRECTORY_BATCH { records.resize(base+DIRECTORY_BATCH,0); }
            let n = unix::hx_getdents(records[base..base+DIRECTORY_BATCH],fd);
            if n < 0 { return false; }
            if n == 0 {
                let up = if i == 0 { parent } else { stack[i-1].fd };
                if !matches_entry(up,stack[i].name,stack[i].meta) ||
                   unix::hx_unlink_at(stack[i].name,up,1) < 0 { return false; }
                let _ = unix::hx_close(fd);
                let _ = stack.pop();
                continue;
            }
            stack[i].offset = 0;
            stack[i].end = n;
        }

        let start = base+stack[i].offset;
        let item = next_entry(records[base..base+stack[i].end],stack[i].offset);
        if item.len == 0 { return false; }
        if item == "." || item == ".." { continue; }
        // Unlink symlinks themselves, including dangling links. EISDIR
        // is the Linux fallback for filesystems reporting DT_UNKNOWN.
        if records[start+18] != 4 {
            let rc = unix::hx_unlink_at(item,fd,0);
            if rc == 0 || rc == -2 { continue; }
            if rc != -21 { return false; }
        }
        let child = unix::hx_opendir_at(item,fd);
        if child == -2 { continue; }
        if child < 0 { return false; }
        let meta = path::descriptor(child);
        if !meta.exists || meta.device != old.device || meta.inode != path::number(records,start,8) {
            let _ = unix::hx_close(child);
            return false;
        }
        var frame = Removal { fd:child, meta:meta };
        frame.name.append(item);
        stack.push(frame);
    }
    true
}
