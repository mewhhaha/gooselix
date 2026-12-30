// helix-vcs/src/diff/worker.rs. A Linux child sees the exact base and
// document that were current at fork. It only returns half-open line
// ranges. The editor publishes them together after a successful exit.
namespace vcs;

import std;
import binary;
import slice_pool;
import stdx.pool;
import platform.linux;
import vcs.diff;
import vcs.process;

let MAX_DIFF_TASKS = 2;
let HUNKS_PER_PACKET = 2048;
let WAITING_HEADER = -2;
var running_diffs = 0;
var changes = slice_pool<Hunk> {};

struct DiffTask {
    pid: i64 = -1, fd: i64 = -1,
    count: i64 = WAITING_HEADER, at: i64 = 0, received: i64 = 0,
}

// The socket is SOCK_SEQPACKET. Each successful send is one complete
// message. A closed parent socket or cancellation interrupts a full pipe.
fn send_packet(fd: i64, bytes: const u8[:]) -> bool {
    while true {
        let n = unix::hx_send(bytes, fd);
        if n == bytes.len { return true; }
        if n == -4 { continue; }
        if n != -11 { return false; }
        let ready = unix::hx_poll(fd, -1, 4, 100);
        if ready < 0 && ready != -4 { return false; }
    }
    false
}

fn compute_diff(fd: i64, base: const u8[:], offsets: const i64[:], doc: const u8[:]) -> bool {
    var hunks: Hunk[>..] = [];
    let ok = perform_diff(base, offsets, doc, hunks);
    var packet: u8[>..] = [];
    binary::write_i32le(packet, if ok { hunks.len as i32 } else { -1 });
    if !send_packet(fd, packet) { return false; }
    if !ok { return true; }
    var start = 0;
    while start < hunks.len {
        let past = min(start + HUNKS_PER_PACKET, hunks.len);
        packet.clear();
        for h in hunks[start..past] {
            binary::write_u32le(packet, h.before_start as u32);
            binary::write_u32le(packet, h.before_end as u32);
            binary::write_u32le(packet, h.after_start as u32);
            binary::write_u32le(packet, h.after_end as u32);
        }
        if !send_packet(fd, packet) { return false; }
        start = past;
    }
    true
}

fn submit_diff(task: DiffTask&, base: const u8[:], offsets: const i64[:], doc: const u8[:]) -> bool {
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { return false; }
    if pid == 0 {
        let _ = unix::hx_worker_isolate(fd[0]);
        let ok = compute_diff(fd[0], base, offsets, doc);
        unix::hx_writer_exit(if ok { 0 } else { 1 });
        abort("diff worker did not exit");
    }
    task = DiffTask { pid: pid, fd: fd[0], .. };
    running_diffs++;
    true
}

fn close_diff_channel(task: DiffTask&) {
    let _ = unix::hx_close(task.fd);
    task.pid = -1;
    task.fd = -1;
    running_diffs--;
}

fn cancel_diff(task: DiffTask&) {
    if task.pid <= 0 { return; }
    let pid = task.pid;
    close_diff_channel(task);
    retire_child(pid);
    if task.count > 0 { free_slice(changes, changes.items[task.at..task.at + task.count]); }
    task = DiffTask {};
}

fn accept_packet(task: DiffTask&, bytes: const u8[:]) -> bool {
    if task.count == WAITING_HEADER {
        if bytes.len != 4 { return false; }
        let n, _ = binary::read_i32le(bytes, 0);
        if n < -1 || n > MAX_DIFF_LINES { return false; }
        if n > 0 && !pooled::fits(changes,n,unix::document_limit() / 32) { return false; }
        task.count = n;
        if n > 0 {
            let allocation = alloc_slice(changes, n);
            task.at = changes.items.range_index(allocation);
        }
        return true;
    }
    if bytes.len % 16 != 0 || bytes.len / 16 > task.count - task.received { return false; }
    for i in bytes.len / 16 {
        let a, _ = binary::read_u32le(bytes, i * 16);
        let b, _ = binary::read_u32le(bytes, i * 16 + 4);
        let c, _ = binary::read_u32le(bytes, i * 16 + 8);
        let d, _ = binary::read_u32le(bytes, i * 16 + 12);
        changes.items[task.at + task.received] = Hunk { a, b, c, d };
        task.received++;
    }
    true
}

// Read at most 256 KiB each tick. Explicit motions may wait, but must
// drain the result socket before waiting for a full producer to exit.
fn collect_diff(task: DiffTask&, wait: bool) -> bool {
    var packet: u8[32768] = [0; 32768];
    var budget = 8;
    while task.count == WAITING_HEADER || task.received < task.count {
        if !wait && budget <= 0 { return false; }
        let n = unix::hx_receive(packet[..], task.fd);
        if n == -4 { continue; }
        if n == -11 {
            if !wait { return false; }
            let _ = unix::hx_poll(task.fd, -1, 1, 25);
            continue;
        }
        if n <= 0 || !accept_packet(task, packet[..n]) { cancel_diff(task); return true; }
        budget--;
    }
    let code = wait_child(task.pid, wait);
    if code == -11 { return false; }
    if code != 0 { cancel_diff(task); return true; }
    close_diff_channel(task);
    true
}
