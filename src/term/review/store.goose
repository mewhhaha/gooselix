// helix-term/src/review/store.rs. Transactions share flock with the Rust
// editor and replace the sidecar atomically in its own directory.
namespace review;

import term.review.serde;
import stdx.fs;

let SUFFIX: const u8[:] = ".review.json";
let LOCK_SUFFIX: const u8[:] = ".review.json.lock";

fn sidecar_path(file: const u8[:], out: u8[>..]&) { format(out, file, SUFFIX); }

fn load(path: const u8[:], s: Store&, err: u8[>..]&) -> bool {
    let meta = path::metadata(path);
    if !meta.exists && unix::hx_access(path, 0) == -2 { return true; }
    var data: u8[>..] = [];
    var msg: u8[>..] = [];
    if meta.size > MAX_SIDECAR_BYTES { msg.append("Review sidecar is too large"); }
    else if !path::regular(meta) { msg.append("Expected a regular file"); }
    else if read_limited(path, false, false, MAX_SIDECAR_BYTES, data, msg) && data.len > MAX_SIDECAR_BYTES {
        msg.append("Review sidecar is too large");
    }
    if msg.len > 0 { format(err, "Cannot read ", path, ": ", msg); return false; }
    from_bytes(s, data, err)
}

fn current_lock(path: const u8[:], create: bool, err: u8[>..]&) -> i64 {
    // O_RDWR | O_NOFOLLOW, optionally O_CREAT.
    let flags = if create { 0x20042 } else { 0x20002 };
    loop {
        let fd = unix::hx_open(path, flags, 438);
        if fd == -2 && !create { return -1; }
        if fd < 0 { err.append("Cannot open review lock"); return -1; }
        var result = unix::hx_lock(fd, 2);
        while result == -4 { result = unix::hx_lock(fd, 2); }
        if result < 0 {
            let _ = unix::hx_close(fd);
            err.append("Cannot lock review sidecar");
            return -1;
        }
        // A cleaner may have unlinked this pathname while we waited. Check
        // both device and inode of the held file, then retry with a new fd.
        var link: u8[>..] = [];
        format(link, "/proc/self/fd/", fd);
        var held: u8[256] = [0; 256];
        var named: u8[256] = [0; 256];
        let a = unix::hx_stat(link, held[..], 0);
        let b = unix::hx_stat(path, named[..], 256);
        if a == 0 && b == 0 && held[32..40] == named[32..40] && held[136..144] == named[136..144] {
            return fd;
        }
        let _ = unix::hx_close(fd);
        if a < 0 || (b < 0 && b != -2) { err.append("Cannot verify review lock"); return -1; }
    }
}

fn save_locked(path: const u8[:], s: const Store&, err: u8[>..]&) -> bool {
    if !s.dirty { return true; }
    if !validate(s, err) { return false; }
    if s.reviews.len == 0 && s.threads.len == 0 {
        if unix::hx_access(path, 0) == -2 || delete_file(path) { return true; }
        return fail(err, "Cannot remove review sidecar");
    }
    var compact: u8[>..] = [];
    var data: u8[>..] = [];
    to_bytes(s, compact);
    if compact.len > MAX_SIDECAR_BYTES { return fail(err, "Review sidecar is too large"); }
    if !pretty(compact, data, false) { return fail(err, "Cannot encode review sidecar"); }
    if data.len > MAX_SIDECAR_BYTES { return fail(err, "Review sidecar is too large"); }
    var meta = path::metadata(path);
    meta.mode = 384;
    var cause: u8[>..] = [];
    if !disk::replace(path, data, meta, cause) { format(err, "Cannot save ", path); return false; }
    true
}

fn transaction<F>(path: const u8[:], err: u8[>..]&) -> bool {
    var lock: u8[>..] = [];
    format(lock, path, ".lock");
    let fd = current_lock(lock, true, err);
    if fd < 0 { return false; }
    var s = Store {};
    let ok = load(path, s, err) && F(s) && save_locked(path, s, err);
    let _ = unix::hx_close(fd);
    return ok;
}

fn clean_orphan_lock(lock: const u8[:], dry_run: bool, err: u8[>..]&) -> bool {
    let path = lock[..lock.len - 5];
    if unix::hx_access(path, 0) != -2 { return false; }
    if dry_run { return true; }
    let fd = current_lock(lock, false, err);
    if fd < 0 { return false; }
    let eligible = unix::hx_access(path, 0) == -2;
    let removed = eligible && delete_file(lock);
    if eligible && !removed { format(err, "Cannot remove ", lock); }
    let _ = unix::hx_close(fd);
    removed
}
