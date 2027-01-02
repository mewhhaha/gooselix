// helix-vcs/src/lib.rs::for_each_changed_file. The scan runs in a forked
// child, so it neither holds up a frame nor outlives the picker.
namespace vcs;

import vcs.process;
import vcs.status;
import platform.linux;

let NO_PROVIDER = "no diff provider returns success";

root struct StatusTask {
    pid: i64 = -1, fd: i64 = -1,
    // The directory that all paths of the rows are relative to.
    root: u8[>..] = [],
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

fn code_change(code: u8) -> ChangeKind {
    match code {
        '?' => ChangeKind.Untracked, 'A' => ChangeKind.Added, 'M' => ChangeKind.Modified,
        'U' => ChangeKind.Conflict, 'D' => ChangeKind.Deleted, 'R' => ChangeKind.Renamed, _ => ChangeKind.None,
    }
}

// File names may contain any byte except NUL, including LF or tabs.
fn append_row(c: FileChange, out: u8[>..]&) -> bool {
    if c.path.len+c.from.len+c.via.len+5 > unix::document_limit()-out.len { return false; }
    out.push(change_code(c.staged));
    out.push(change_code(c.unstaged));
    for name in [c.path, c.from, c.via] { out.append(name); out.push(0); }
    true
}

// The first byte of a packet tells what the rest is a part of.
let ROWS: u8 = 1;
let ROOT: u8 = 2;
let FAILURE: u8 = 3;
let PACKET = 32768;

fn send_part(fd: i64, part: u8, data: const u8[:]) -> bool {
    var at = 0;
    while at < data.len {
        let end = min(at+PACKET-1, data.len);
        var packet: u8[>..] = [part];
        packet.append(data[at..end]);
        if !unix::send_packet(fd, packet) { return false; }
        at = end;
    }
    true
}

fn send_status(fd: i64, cwd: const u8[:], trusted: bool) -> bool {
    var rows: u8[>..] = [];
    var root: u8[>..] = [];
    var failure: u8[>..] = [];
    var room = true;
    let found = for_each_changed_file(cwd, trusted, root, failure) { change => room = append_row(change, rows); room };
    if !found { failure.append(NO_PROVIDER); }
    room && send_part(fd, ROOT, root) && send_part(fd, ROWS, rows) && send_part(fd, FAILURE, failure)
}

fn next_field(data: const u8[:], at: i64&) -> const u8[:] {
    let start = at;
    at += find(data[at..], "\x00")+1;
    data[start..at-1]
}

fn status_rows<F>(data: const u8[:]) {
    var at = 0;
    while at < data.len {
        let staged = code_change(data[at]);
        let unstaged = code_change(data[at+1]);
        at += 2;
        let path = next_field(data, at);
        let from = next_field(data, at);
        let via = next_field(data, at);
        if !F(FileChange { path, from, via, staged, unstaged }) { return; }
    }
}

fn start_status(task: StatusTask&, cwd: const u8[:], trusted: bool) {
    cancel_status(task);
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { task.complete = true; return; }
    if pid == 0 {
        let _ = unix::hx_lead_group();
        let _ = unix::hx_reader_isolate(fd[0]);
        let ok = send_status(fd[0], cwd, trusted);
        unix::hx_writer_exit(if ok { 0 } else { 1 });
        abort("status worker did not exit");
    }
    task.pid = pid;
    task.fd = fd[0];
}

fn stop_status(task: StatusTask&) {
    if task.fd >= 0 { let _ = unix::hx_close(task.fd); }
    // Filter commands belong to the group of the worker.
    if task.pid > 0 { retire_child(task.pid, true); }
    task.pid = -1;
    task.fd = -1;
}

fn cancel_status(task: StatusTask&) {
    stop_status(task);
    task.complete = false;
    task.valid = false;
    task.root.clear();
    task.rows.clear();
    task.failure.clear();
}

// Bound each polling turn and wait for EOF before reaping the worker. Rows
// become visible together. Return whether the scan has ended.
fn collect_status(task: StatusTask&, wait: bool = false) -> bool {
    var packet: u8[PACKET] = [0;PACKET];
    var budget = 8;
    while task.pid > 0 && (wait || budget > 0) {
        budget--;
        let n = unix::hx_receive(packet[..], task.fd);
        if n == unix::EINTR { continue; }
        if n == unix::EAGAIN {
            if !wait { return false; }
            let _ = unix::hx_poll(task.fd, -1, 1, 25);
            continue;
        }
        if n > 0 && n <= unix::document_limit()-task.rows.len {
            if packet[0] == ROWS { task.rows.append(packet[1..n]); }
            else if packet[0] == ROOT { task.root.append(packet[1..n]); }
            else { task.failure.append(packet[1..n]); }
            continue;
        }
        if n == 0 {
            let code = unix::wait_child(task.pid, wait);
            if code == unix::EAGAIN { return false; }
            task.valid = code == 0;
            task.pid = -1;
        }
        // The last row of a worker that failed can be incomplete.
        if !task.valid { task.rows.clear(); }
        stop_status(task);
        task.complete = true;
    }
    task.pid <= 0
}
