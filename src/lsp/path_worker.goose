// helix-term/src/handlers/completion/path.rs. A directory can live
// on a slow filesystem. Run both read_dir and per-entry metadata calls
// outside the input loop, with a separate socket for each generation.
namespace path_work;

import platform.worker;
import stdx.remove;
import core.chars;

root struct Worker {
    pid: i64 = -1,
    socket: i64 = -1,
    exited: i64[>..] = [],
}
var worker = Worker {};

fn active() -> bool { worker.pid > 0 }

fn collect<F>(directory: const u8[:], capacity: i64) -> bool {
    var target: u8[>..] = [];
    if !path::resolve_target(directory, target) { return false; }
    let limit = unix::document_limit();
    var names = 0;
    var size = 0;
    fn offer(fd: i64, entry: const u8[:]) -> bool {
        if !hx::valid_utf8(entry) { return true; }
        if size + entry.len > limit || names >= capacity { return false; }
        // Like DirEntry::metadata, inspect the link itself. Reading by
        // directory descriptor also covers entries beyond PATH_MAX.
        let meta = path::metadata_at(fd, entry);
        if !meta.exists { return true; }
        names++;
        size += entry.len;
        F(entry, meta.mode as u16)
    }
    disk::every_entry_at(target, path::metadata(target)) { fd, entry, kind => offer(fd, entry) }
}

fn produce(fd: i64, directory: const u8[:], capacity: i64) -> bool {
    var packet: u8[>..] = [];
    fn send(entry: const u8[:], mode: u16) -> bool {
        if packet.len + entry.len + 3 > 32768 {
            if !unix::send_packet(fd, packet) { return false; }
            packet.clear();
        }
        // Linux names are 1..255 bytes. Length framing preserves newlines.
        packet.push(entry.len as u8);
        packet.push((mode & 255) as u8);
        packet.push((mode >> 8) as u8);
        packet.append(entry);
        true
    }
    let ok = collect(directory, capacity) { entry, mode => send(entry, mode) };
    if !ok { return false; }
    packet.len == 0 || unix::send_packet(fd, packet)
}

fn cancel(wait: bool = false) {
    if active() {
        let _ = unix::hx_close(worker.socket);
        unix::retire_child(worker.exited, worker.pid);
        worker.pid = -1;
        worker.socket = -1;
    }
    unix::reap_children(worker.exited, wait);
}

fn start(directory: const u8[:], capacity: i64) -> bool {
    var channel: i32[1] = [-1];
    let child = unix::hx_writer_start(channel[..]);
    if child < 0 { return false; }
    if child == 0 {
        let _ = unix::hx_worker_isolate(channel[0]);
        let ok = produce(channel[0], directory, capacity);
        unix::hx_writer_exit(if ok { 0 } else { 1 });
        abort("path worker did not exit");
    }
    worker.pid = child;
    worker.socket = channel[0];
    true
}

// Only the last packet and a normal exit make the snapshot visible.
// Bound each turn even when the child stays ahead of the terminal.
fn receive<F>() -> bool {
    unix::reap_children(worker.exited);
    if !active() { return false; }
    var packet: u8[32768] = [0;32768];
    for _ in 8 {
        let n = unix::hx_receive(packet[..], worker.socket);
        if n == -4 { continue; }
        if n == -11 { return false; }
        if n == 0 {
            let code = unix::wait_child(worker.pid, false);
            if code == -11 { return false; }
            let _ = unix::hx_close(worker.socket);
            worker.socket = -1;
            worker.pid = -1;
            return code == 0;
        }
        if n < 0 { cancel(); return false; }
        var at = 0;
        while at < n {
            let end = at + 3 + packet[at];
            if end > n || packet[at] == 0 { cancel(); return false; }
            let mode = (packet[at+1] as u16) | ((packet[at+2] as u16) << 8);
            F(packet[at+3..end], mode);
            at = end;
        }
    }
    false
}
