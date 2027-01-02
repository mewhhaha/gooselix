// Most files of a large worktree look as the index describes them. Other
// processes find those while the scan looks for untracked files. What they
// do not vouch for, the scan compares itself.
namespace git;

import std;
import platform.linux;
import platform.worker;
import stdx.cpu;
import git.index;
import git.worktree;

// Fewer entries than this are not worth a process.
let SCOUT_ENTRIES = 4096;
let MAX_SCOUTS = 8;
let SCOUT_PACKET = 16384;

struct Scout { pid: i64, fd: i64 }

// A byte for each entry, which is 1 if its file is unchanged.
root struct Scouts { list: Scout[>..] = [], same: u8[>..] = [] }

fn looks_same(w: Worktree&, e: IndexEntry, file: const u8[:], written: i64) -> bool {
    if entry_stage(e) != 0 || e.flags & (ENTRY_ASSUME_VALID | ENTRY_SKIP_WORKTREE | ENTRY_INTENT_TO_ADD) != 0 { return false; }
    let parent = enter_directory(w, parent_dir(file));
    var stat = FileStat {};
    parent >= 0 && !climbs(file_name(file)) && stat_file(parent, file_name(file), stat) == 0 && settled(w, e, stat, written)
}

fn scout(w: Worktree&, index: const Index&, entries: const IndexEntry[:], fd: i64) -> bool {
    var packet: u8[>..] = [];
    for e, i in entries {
        packet.push(if looks_same(w, e, entry_path(index, e), index.mtime) { 1 } else { 0 });
        if packet.len < SCOUT_PACKET && i+1 < entries.len { continue; }
        if !unix::send_packet(fd, packet) { return false; }
        packet.clear();
    }
    true
}

fn send_scouts(s: Scouts&, w: Worktree&, index: const Index&) {
    let n = index.entries.len;
    let count = min(n/SCOUT_ENTRIES, min(cpu::parallelism(), MAX_SCOUTS));
    for i in count {
        var fd: i32[1] = [-1];
        let pid = unix::hx_writer_start(fd[..]);
        if pid == 0 {
            let ok = scout(w, index, index.entries[n*i/count..n*(i+1)/count], fd[0]);
            unix::hx_writer_exit(if ok { 0 } else { 1 });
        }
        s.list.push(Scout { pid: pid, fd: fd[0] });
    }
}

// A scout that ends early leaves its entries to the scan.
fn await_scouts(s: Scouts&, index: const Index&) {
    var packet: u8[SCOUT_PACKET] = [0;SCOUT_PACKET];
    let n = index.entries.len;
    for scout, i in s.list {
        while scout.pid > 0 {
            let size = unix::hx_receive(packet[..], scout.fd);
            if size > 0 { s.same.append(packet[..size]); }
            else if size == unix::EAGAIN { let _ = unix::hx_poll(scout.fd, -1, 1, -1); }
            else if size != unix::EINTR { break; }
        }
        s.same.resize(n*(i+1)/s.list.len, 0);
    }
    dismiss_scouts(s);
}

fn dismiss_scouts(s: Scouts&) {
    for scout in s.list {
        if scout.pid <= 0 { continue; }
        let _ = unix::hx_close(scout.fd);
        let _ = unix::wait_child(scout.pid, true);
    }
    s.list.clear();
}
