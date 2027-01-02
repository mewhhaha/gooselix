// Searches a large workspace on all processors. The editor forks a leader
// when a search takes longer than a moment. The leader goes on with the walk
// and deals the files out to helpers in turns. It passes their rows on in
// the same order, so the picker shows what a search of one file after the
// other would find. Open documents can change, so the editor searches them.
namespace editor;
import core.search.workspace;
import loader.walk;
import platform.linux;
import platform.worker;
import stdx.cpu;
import stdx.path;
import term.commands.global_search.file;
import view.editor;

const SEARCH_PACKET = 32768;
const MAX_HELPERS = 7;
// A job is a few files. Each helper has some jobs waiting.
const JOB_FILES = 64;
const JOBS_WAITING = 8;

// The parts of a packet, which starts with 1 if it ends a job. A file name
// comes before the rows in it. The name of an open document comes alone.
const FILE = 'F';
const DOCUMENT = 'D';
const ROWS = 'R';
// The leader has passed everything on.
const END = 'E';

// The editor's end of the leader, and a packet from it that is read in parts.
root struct SearchLeader {
    pid: i64 = -1,
    fd: i64 = -1,
    packet: u8[>..] = [],
    at: i64 = 0,
    size: i64 = 0,
}

var leader = SearchLeader {};
var retired_leaders: i64[>..] = [];

fn stop_search_leader() {
    if leader.fd >= 0 { let _ = unix::hx_close(leader.fd); }
    unix::retire_child(retired_leaders, leader.pid, true);
    unix::reap_children(retired_leaders);
    leader.pid = -1;
    leader.fd = -1;
    leader.at = 0;
    leader.size = 0;
}

fn put_name(out: u8[>..]&, part: u8, name: const u8[:]) {
    out.push(part);
    out.push((name.len & 255) as u8);
    out.push((name.len >> 8) as u8);
    out.append(name);
}

fn put_number(out: u8[>..]&, value: i64) {
    for i in 5 { out.push(((value >> (8*i)) & 255) as u8); }
}

fn search_exit() {
    unix::hx_writer_exit(0);
    abort("search worker did not exit");
}

fn send_or_exit(fd: i64, packet: const u8[:]) {
    if !unix::send_packet(fd, packet) { search_exit(); }
}

// Receive a packet. Nothing is left to do once the other end is closed.
fn receive_or_exit(fd: i64, packet: u8[:]) -> const u8[:] {
    loop {
        let n = unix::hx_receive(packet, fd);
        if n > 0 { return packet[..n]; }
        if n != -11 && n != -4 { search_exit(); }
        let _ = unix::hx_poll(fd, -1, 1, -1);
    }
}

fn search_for_leader(e: const Editor&, s: WorkspaceScan&, name: const u8[:], out: u8[>..]&, fd: i64) {
    if out.len+name.len+3 > SEARCH_PACKET { send_or_exit(fd, out); out.clear(); out.push(0); }
    open_search_file(e, s, name);
    if s.document >= 0 { put_name(out, DOCUMENT, name); end_search_file(s); return; }
    var named = false;
    while s.file.len > 0 {
        let rows, more = next_search_rows(e, s, 0);
        if more { read_search_chunk(s); continue; }
        if !rows.found() { end_search_file(s); return; }
        if !named { put_name(out, FILE, name); named = true; }
        out.push(ROWS);
        out.push(if rows.extend { 1 } else { 0 });
        put_number(out, rows.first);
        put_number(out, rows.last);
        // Leave room for another name.
        if out.len > SEARCH_PACKET/2 { send_or_exit(fd, out); out.clear(); out.push(0); }
    }
}

fn help_search(e: const Editor&, s: WorkspaceScan&, fd: i64) {
    let _ = unix::hx_worker_isolate(fd);
    var names: u8[SEARCH_PACKET] = [0;SEARCH_PACKET];
    var out: u8[>..] = [];
    loop {
        let job = receive_or_exit(fd, names[..]);
        out.clear();
        out.push(0);
        for name in split(job[..job.len-1], 0) { search_for_leader(e, s, name, out, fd); }
        out[0] = 1;
        send_or_exit(fd, out);
    }
}

// Collect the names of a job. False when there are no more files.
fn next_job(s: WorkspaceScan&, job: u8[>..]&) -> bool {
    job.clear();
    for _ in JOB_FILES {
        while s.next >= s.names.len {
            if !s.walking { return job.len > 0; }
            s.names.clear();
            s.next = 0;
            s.walking = walk::next_files(s.names, clock_ns()+500000);
        }
        let start = s.next;
        let name = next_search_name(s);
        if job.len+name.len+1 > SEARCH_PACKET { s.next = start; return true; }
        job.append(name);
        job.push(0);
    }
    true
}

fn lead_search(e: const Editor&, s: WorkspaceScan&, editor: i64, helpers: i64) {
    let _ = unix::hx_lead_group();
    let _ = unix::hx_worker_isolate(editor);
    s.folder_fd = -1;
    var fds: i64[>..] = [];
    for _ in helpers {
        var fd: i32[1] = [-1];
        let pid = unix::hx_writer_start(fd[..]);
        if pid == 0 { help_search(e, s, fd[0]); }
        if pid > 0 { fds.push(fd[0]); }
    }
    if fds.len == 0 { search_exit(); }
    var packet: u8[SEARCH_PACKET] = [0;SEARCH_PACKET];
    var job: u8[>..] = [];
    var out: u8[>..] = [];
    var dealt = 0;
    var finished = 0;
    var more = next_job(s, job);
    while more || finished < dealt {
        if more && dealt-finished < JOBS_WAITING*fds.len {
            send_or_exit(fds[dealt%fds.len], job);
            dealt += 1;
            more = next_job(s, job);
            // See if there are rows before the next job.
            if more && unix::hx_poll(fds[finished%fds.len], -1, 1, 0) <= 0 { continue; }
        }
        let fd = fds[finished%fds.len];
        if out.len > 0 && unix::hx_poll(fd, -1, 1, 0) <= 0 { send_or_exit(editor, out); out.clear(); }
        // A closed end wakes this up as well.
        if unix::hx_poll(fd, editor, 1, -1) == 2 { search_exit(); }
        let part = receive_or_exit(fd, packet[..]);
        if out.len+part.len > SEARCH_PACKET { send_or_exit(editor, out); out.clear(); }
        out.append(part[1..]);
        if part[0] == 1 { finished += 1; }
    }
    if out.len == SEARCH_PACKET { send_or_exit(editor, out); out.clear(); }
    out.push(END);
    send_or_exit(editor, out);
    search_exit();
}

// Hand the rest of the files over. The scan must be between two files.
fn start_search_leader(e: const Editor&, s: WorkspaceScan&) -> bool {
    let processors = cpu::parallelism();
    if processors < 2 { return false; }
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { return false; }
    if pid == 0 { lead_search(e, s, fd[0], clamp(processors-1, 1, MAX_HELPERS)); }
    leader.pid = pid;
    leader.fd = fd[0];
    // Only the leader goes on with the walk.
    walk::cancel_files();
    s.names.clear();
    s.next = 0;
    s.walking = false;
    true
}

enum Reply {
    Empty,
    File { name: const u8[:] },
    Document { name: const u8[:] },
    Rows { rows: hgrep::Rows },
    End,
    Lost,
}

fn take_bytes(size: i64) -> const u8[:] {
    leader.at += size;
    return leader.packet[leader.at-size..leader.at];
}

fn take_name() -> const u8[:] { take_bytes(path::number(take_bytes(2), 0, 2)) }

// The next part that the leader has sent.
fn next_reply() -> Reply {
    if leader.at == leader.size {
        if leader.packet.len == 0 { leader.packet.resize(SEARCH_PACKET, 0); }
        let n = unix::hx_receive(leader.packet[..], leader.fd);
        if n == -11 || n == -4 { return Reply.Empty; }
        if n <= 0 { return Reply.Lost; }
        leader.at = 0;
        leader.size = n;
    }
    let part = take_bytes(1)[0];
    if part == FILE { return Reply.File { name: take_name() }; }
    if part == DOCUMENT { return Reply.Document { name: take_name() }; }
    if part != ROWS { return if part == END { Reply.End } else { Reply.Lost }; }
    let data = take_bytes(11);
    let rows = hgrep::Rows { first: path::number(data, 1, 5), last: path::number(data, 6, 5), extend: data[0] == 1 };
    return Reply.Rows { rows: rows };
}
