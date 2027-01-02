// Read-only access to the files that make up a repository and its worktree.
namespace git;

import std;
import os;
import platform.linux;
import stdx.fs;
import stdx.path;

let ENOENT: i64 = -2;
let EIO: i64 = -5;
let ENOTDIR: i64 = -20;
let EISDIR: i64 = -21;
let EFBIG: i64 = -27;
let ELOOP: i64 = -40;

// A link in a repository can lead to a device or a pipe without an end.
let DEVICE_LIMIT = 1 << 20;

// Append the whole file or return a negative Linux error. A caller sharing
// one output buffer keeps what it appended before the failure.
fn read_all(name: const u8[:], out: u8[>..]&, follow: bool = true, parent: i64 = -100) -> i64 {
    let fd = unix::hx_open_at(name, parent, if follow { 1 } else { 0 });
    if fd < 0 { return fd; }
    defer { let _ = unix::hx_close(fd); }
    var limit = unix::document_limit();
    let start = out.len;
    var checked = false;
    var chunk: u8[16384] = [0;16384];
    loop {
        if !checked && out.len-start >= DEVICE_LIMIT {
            checked = true;
            if !path::regular(path::descriptor(fd)) { limit = out.len; }
        }
        let n = unix::hx_read(chunk[..], fd);
        if n == -4 { continue; }
        if n <= 0 { return n; }
        if n > limit - out.len { return EFBIG; }
        out.append(chunk[..n]);
    }
}

// io::ErrorKind::NotFound or a name whose type cannot be read as a file.
fn missing_file(status: i64) -> bool { status == ENOENT || status == EISDIR || status == ENOTDIR }

// unicode-bom 2.0 recognizes every registered mark, not only UTF-8.
fn bom_length(text: const u8[:]) -> i64 {
    for mark in ["\xff\xfe\0\0", "\0\0\xfe\xff", "\x84\x31\x95\x33", "\xdd\x73\x66\x73", "\xfb\xee\x28", "\x0e\xfe\xff",
                 "\xf7\x64\x4c", "\xef\xbb\xbf", "\xfe\xff", "\xff\xfe"] {
        if starts_with(text, mark) { return mark.len; }
    }
    if text.len >= 4 && starts_with(text, "+/v") &&
       (text[3] == '8' || text[3] == '9' || text[3] == '+' || text[3] == '/') { return 3; }
    0
}

// gix_path::normalize resolves ".." by name. The base replaces the empty
// start of a relative path that climbs above itself.
fn normalize_path(name: const u8[:], base: const u8[:], out: u8[>..]&) -> bool {
    let start = out.len;
    if !starts_with(name, "/") { out.append(base); }
    var at = 0;
    while at < name.len {
        var end = at;
        while end < name.len && name[end] != '/' { end++; }
        let part = name[at..end];
        at = end + 1;
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            let slash = path::last_separator(out[start..], '/');
            if slash < 0 || out.len - start <= 1 { return false; }
            out.pop_n(out.len - start - slash);
            continue;
        }
        if out.len == start || out[out.len-1] != '/' { out.push('/'); }
        out.append(part);
    }
    if out.len == start { out.push('/'); }
    true
}

// gix_path::realpath keeps missing components instead of failing.
fn real_path(name: const u8[:], out: u8[>..]&) -> bool {
    if name.len == 0 { return false; }
    var rest: u8[>..] = [];
    var next: u8[>..] = [];
    var link: u8[4096] = [0;4096];
    if name[0] != '/' {
        if !path::working_dir(rest) { return false; }
        rest.push('/');
    }
    rest.append(name);
    let start = out.len;
    var at = 0;
    var links = 0;
    while at < rest.len {
        var end = at;
        while end < rest.len && rest[end] != '/' { end++; }
        let part = rest[at..end];
        at = end + 1;
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            if out.len == start { return false; }
            out.pop_n(out.len - start - path::last_separator(out[start..], '/'));
            continue;
        }
        let before = out.len;
        out.push('/');
        out.append(part);
        let n = unix::hx_readlink(out[start..], link[..]);
        if n <= 0 { continue; }
        links += 1;
        if links > 32 || n == link.len { return false; }
        next.clear();
        next.append(link[..n]);
        if at < rest.len { next.push('/'); next.append(rest[at..]); }
        rest.clear();
        rest.append(next);
        at = 0;
        out.pop_n(out.len - (if link[0] == '/' { start } else { before }));
    }
    if out.len == start { out.push('/'); }
    true
}

// bstr::lines: a newline ends a line, a CR before it belongs to the end.
fn next_line(text: const u8[:], at: i64&) -> const u8[:] {
    let start = at;
    while at < text.len && text[at] != '\n' { at++; }
    let ended = at < text.len;
    let end = if ended && at > start && text[at-1] == '\r' { at-1 } else { at };
    if ended { at++; }
    text[start..end]
}
