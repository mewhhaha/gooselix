// helix-vcs/src/git.rs::status performs worktree probes and rename
// matching away from the editor loop. The child sees immutable copies of
// the raw status and index blobs and publishes only complete sorted rows.
namespace vcs;

import vcs.process;
import vcs.status;
import platform.linux;

root struct StatusTask {
    pid: i64 = -1, fd: i64 = -1,
    rows: u8[>..] = [],
    failure: u8[>..] = [],
    complete: bool = false,
    valid: bool = false,
}

fn change_code(kind: ChangeKind) -> u8 {
    match kind {
        None => ' ', Untracked => '?', Added => 'A', Modified => 'M',
        Conflict => 'U', Deleted => 'D', Renamed => 'R',
    }
}

// File names may contain any byte except NUL, including LF or tabs.
// Keep both source names for a staged rename followed by another move.
fn compute_status(fd: i64, root: const u8[:], raw: const u8[:], blobs: const u8[:],
                  attrs: const u8[:], config: MoveConfig, tracked: const u8[:] = "",
                  module_error: const u8[:] = "") -> bool {
    var packet: u8[>..] = [];
    var ok = true;
    var failure: u8[>..] = [];
    let valid = merged_status(root, raw, blobs, failure, attrs, config, tracked, module_error) { c =>
        let size = 5 + c.path.len + c.from.len + c.via.len;
        if size > 32768 { ok = false; }
        if ok && packet.len + size > 32768 {
            ok = unix::send_packet(fd, packet);
            packet.clear();
        }
        if ok {
            packet.push(change_code(c.staged));
            packet.push(change_code(c.unstaged));
            packet.append(c.path);
            packet.push(0);
            packet.append(c.from);
            packet.push(0);
            packet.append(c.via);
            packet.push(0);
        }
        ok
    };
    if !valid || !ok || (packet.len > 0 && !unix::send_packet(fd, packet)) { return false; }
    if failure.len == 0 { return true; }
    // A row always starts with a non-NUL status code. Report errors in
    // a separate final packet, even when there were no staged rows.
    packet.clear();
    packet.push(0);
    packet.append(failure);
    return unix::send_packet(fd, packet);
}

fn status_rows<F>(data: const u8[:]) -> bool {
    var at = 0;
    while at < data.len {
        if at + 5 > data.len { return false; }
        let x = change_kind(data[at]);
        let y = change_kind(data[at + 1]);
        at += 2;
        let size = find(data[at..], "\x00");
        if size <= 0 { return false; }
        let path = data[at..at + size];
        at += size + 1;
        let old = find(data[at..], "\x00");
        if old < 0 { return false; }
        let from = data[at..at + old];
        at += old + 1;
        let middle = find(data[at..], "\x00");
        if middle < 0 { return false; }
        let via = data[at..at + middle];
        at += middle + 1;
        if !F(FileChange { path, from, via, x, y }) { break; }
    }
    true
}

fn submit_status(task: StatusTask&, root: const u8[:], raw: const u8[:], blobs: const u8[:],
                 attrs: const u8[:] = "", config: MoveConfig = MoveConfig {},
                 tracked: const u8[:] = "", module_error: const u8[:] = "") -> bool {
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { return false; }
    if pid == 0 {
        let _ = unix::hx_worker_isolate(fd[0]);
        let ok = compute_status(fd[0], root, raw, blobs, attrs, config, tracked, module_error);
        unix::hx_writer_exit(if ok { 0 } else { 1 });
        abort("status worker did not exit");
    }
    task.pid = pid;
    task.fd = fd[0];
    task.complete = false;
    task.valid = false;
    task.rows.clear();
    task.failure.clear();
    true
}

fn cancel_status(task: StatusTask&) {
    if task.fd >= 0 { let _ = unix::hx_close(task.fd); }
    if task.pid > 0 { retire_child(task.pid); }
    task.pid = -1;
    task.fd = -1;
    task.complete = false;
    task.valid = false;
    task.rows.clear();
    task.failure.clear();
}

// Bound each polling turn and wait for EOF before reaping the writer.
// A canceled or failed task must never publish a partial list.
fn collect_status(task: StatusTask&, deadline: i64) -> bool {
    if task.pid <= 0 { return task.complete; }
    var packet: u8[32768] = [0; 32768];
    let limit = unix::document_limit();
    if clock_ns() >= deadline { cancel_status(task); task.complete = true; return true; }
    for _ in 8 {
        let n = unix::hx_receive(packet[..], task.fd);
        if n == -4 { continue; }
        if n == -11 { return false; }
        if n == 0 {
            let code = unix::wait_child(task.pid, false);
            if code == -11 { return false; }
            let _ = unix::hx_close(task.fd);
            task.pid = -1;
            task.fd = -1;
            task.complete = true;
            task.valid = code == 0;
            return true;
        }
        if n < 0 || n > limit - task.rows.len {
            cancel_status(task);
            task.complete = true;
            return true;
        }
        if packet[0] == 0 { task.failure.append(packet[1..n]); }
        else { task.rows.append(packet[..n]); }
    }
    false
}
