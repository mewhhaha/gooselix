// helix-view/src/editor.rs::delete_path. Traverse with a descriptor for
// each parent and the original bytes of each Linux directory entry. No
// dependence on UTF-8, line delimiters, PATH_MAX below the root, or d_type.
namespace disk;

import binary;
import platform.linux;
import stdx.path;

let DIRECTORY_BATCH: i64 = 4096;

struct Removal {
    fd: i64, name: u8[..256] = [],
    offset: i64 = 0, end: i64 = 0,
}

// linux_dirent64 contains two 64-bit values, a 16-bit record length,
// a type and the NUL-terminated name. Padding is not part of the name.
fn next_entry(data: const u8[:], offset: i64&) -> const u8[:] {
    let a = offset;
    if data.len-a < 20 { return ""; }
    let bytes: i64 = binary::u16le(data, a+16);
    if bytes < 20 || data.len-a < bytes { return ""; }
    offset += bytes;
    var end = a+19;
    while end < offset && data[end] != 0 { end += 1; }
    if end == offset || end-a-19 > 255 { return ""; }
    data[a+19..end]
}

// d_type is a display hint for clients such as path completion. A filesystem
// can return DT_UNKNOWN. Removal always checks the actual descriptor.
const DT_UNKNOWN: u8 = 0;
const DT_DIR: u8 = 4;
const DT_REG: u8 = 8;
const DT_LNK: u8 = 10;

fn every_entry_at<F>(name: const u8[:], expected: path::Metadata) -> bool {
    let fd = unix::hx_opendir_at(name, -100);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    if !path::same_file(expected, path::descriptor(fd)) { return false; }
    var data: u8[4096] = [0;4096];
    loop {
        let n = unix::hx_getdents(data[..], fd);
        if n <= 0 { return n == 0; }
        var offset = 0;
        while offset < n {
            let record = offset;
            let item = next_entry(data[..n], offset);
            if item.len == 0 || (item != "." && item != ".." && !F(fd, item, data[record+18])) { return false; }
        }
    }
}

fn every_entry_with_type<F>(name: const u8[:], expected: path::Metadata) -> bool {
    every_entry_at(name, expected) { fd, item, kind => F(item, kind) }
}

fn every_entry<F>(name: const u8[:], expected: path::Metadata) -> bool {
    every_entry_with_type(name, expected) { item, kind => F(item) }
}

fn empty_directory(name: const u8[:], expected: path::Metadata) -> bool {
    every_entry(name, expected) { item => false }
}

fn close_directories(stack: const Removal[:]) {
    for &frame in stack { let _ = unix::hx_close(frame.fd); }
}

// std::fs::remove_dir and remove_dir_all. A link to a directory is itself
// removed by the recursive form and refused by the other.
fn remove_directory(file: const u8[:], recurse: bool) -> i64 {
    if !recurse { return unix::hx_unlink_at(file, unix::AT_FDCWD, 1); }
    let entry, missing = path::metadata_result(file, false);
    if missing < 0 { return missing; }
    if !path::directory(entry) { return unix::hx_unlink_at(file, unix::AT_FDCWD, 0); }
    let root = unix::hx_opendir_at(file, unix::AT_FDCWD);
    if root < 0 { return root; }
    var stack: Removal[>..] = [];
    stack.push(Removal { fd: root });
    defer { close_directories(stack); }
    var records: u8[>..] = [];
    while stack.len > 0 {
        let i = stack.len-1;
        let fd = stack[i].fd;
        let base = i*DIRECTORY_BATCH;
        if stack[i].offset == stack[i].end {
            if base+DIRECTORY_BATCH > unix::document_limit() { return unix::ENOMEM; }
            if records.len < base+DIRECTORY_BATCH { records.resize(base+DIRECTORY_BATCH, 0); }
            let n = unix::hx_getdents(records[base..base+DIRECTORY_BATCH], fd);
            if n < 0 { return n; }
            if n == 0 {
                let status = if i == 0 { unix::hx_unlink_at(file, unix::AT_FDCWD, 1) }
                             else { unix::hx_unlink_at(stack[i].name, stack[i-1].fd, 1) };
                if status < 0 { return status; }
                let _ = unix::hx_close(fd);
                let _ = stack.pop();
                continue;
            }
            stack[i].offset = 0;
            stack[i].end = n;
        }

        let start = base+stack[i].offset;
        let item = next_entry(records[base..base+stack[i].end], stack[i].offset);
        if item.len == 0 { return unix::EIO; }
        if item == "." || item == ".." { continue; }
        // Unlink symlinks themselves, including dangling links. EISDIR
        // is the Linux fallback for filesystems reporting DT_UNKNOWN.
        if records[start+18] != DT_DIR {
            let status = unix::hx_unlink_at(item, fd, 0);
            if status == 0 || status == unix::ENOENT { continue; }
            if status != unix::EISDIR { return status; }
        }
        let child = unix::hx_opendir_at(item, fd);
        if child == unix::ENOENT { continue; }
        if child < 0 { return child; }
        var frame = Removal { fd: child };
        frame.name.append(item);
        stack.push(frame);
    }
    0
}
