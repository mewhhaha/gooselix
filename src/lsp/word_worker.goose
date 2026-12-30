// helix-view/src/handlers/word_index.rs and helix-core/src/fuzzy.rs.
// A long-lived copy-on-write child owns the large dictionary. The editor
// sends complete word windows, never references to mutable editor text.
// SOCK_SEQPACKET preserves the order of changes and prefix lookups.
namespace word_work;

import std;
import core.diff;
import lsp.word_index;
import platform.linux;

let MAX_PACKET: i64 = 32768;
let RESPONSE_BYTES: i64 = 512*201;

var pid: i64 = -1;
var fd: i64 = -1;
var invalid = false;
var sequence: i64 = 0;
var pending: i64 = 0;
var answer: u8[>..] = [];
var exited: i64[..8] = [];

fn put_id(out: u8[>..]&, value: i64) {
    for i in 8 { out.push(((value >> (i*8)) & 255) as u8); }
}

fn read_id(data: const u8[:]) -> i64 {
    var value = 0;
    for i in 8 { value |= (data[i] as i64) << (i*8); }
    value
}

fn reply(socket: i64, id: i64, labels: const u8[:]) -> bool {
    var part: u8[>..] = [];
    var offset = 0;
    loop {
        part.clear();
        put_id(part,id);
        let end = min(labels.len,offset+MAX_PACKET-9);
        part.push(if end == labels.len { 1 } else { 0 });
        part.append(labels[offset..end]);
        loop {
            let rc = unix::hx_send(part,socket);
            if rc == part.len { break; }
            if rc != -11 || unix::hx_poll(socket,-1,4,100) < 0 { return false; }
        }
        offset = end;
        if offset == labels.len { return true; }
    }
}

fn run(socket: i64) {
    var packet: u8[32768] = [0;32768];
    var batch: u8[>..] = [];
    loop {
        if unix::hx_poll(socket,-1,1,-1) < 0 { return; }
        let n = unix::hx_receive(packet[..],socket);
        if n == -11 { continue; }
        if n <= 0 { return; }
        if packet[0] == 'C' { continue; }
        if packet[0] == 'D' && n >= 3 {
            let split_at = 3+(packet[1] as i64)+256*(packet[2] as i64);
            if split_at > n { return; }
            word_index::adjust(packet[3..split_at],-1);
            word_index::adjust(packet[split_at..n],1);
            continue;
        }
        if packet[0] != 'Q' || n < 10 || packet[9] == 0 { return; }
        // An edit, a replacement lookup or an explicit cancellation
        // invalidates this generation. Skip obsolete ranking promptly.
        if unix::hx_poll(socket,-1,1,0) > 0 { continue; }
        batch.clear();
        word_index::suggestions(packet[10..n],packet[9],socket) { label =>
            batch.append(label);
            batch.push(0);
        };
        if unix::hx_poll(socket,-1,1,0) > 0 { continue; }
        if !reply(socket,read_id(packet[1..9]),batch) { return; }
    }
}

fn reap(wait: bool) {
    var keep = 0;
    for i in exited.len {
        let child = exited[i];
        if unix::hx_wait(child,if wait { 1 } else { 0 }) == -11 {
            exited[keep] = child;
            keep++;
        }
    }
    exited.pop_n(exited.len-keep);
}

fn stop(wait: bool = false) {
    reap(wait);
    if fd >= 0 { let _ = unix::hx_close(fd); }
    if pid > 0 {
        let _ = unix::hx_stop(pid,1);
        let sync = wait || exited.len >= 8;
        if unix::hx_wait(pid,if sync { 1 } else { 0 }) == -11 { exited.push(pid); }
    }
    fd = -1;
    pid = -1;
    invalid = false;
    pending = 0;
    answer.clear();
}

// Dropping a change would leave a stale dictionary. Restart from the
// current snapshots on the next query if a write would block or an edit
// is too large for a packet. No waiting for a slow worker on input.
fn discard() {
    stop();
    invalid = true;
}

fn start<F>() -> bool {
    stop();
    var channel: i32[1] = [-1];
    let child = unix::hx_writer_start(channel[..]);
    if child < 0 { return false; }
    if child == 0 {
        let _ = unix::hx_worker_isolate(channel[0]);
        F();
        run(channel[0]);
        unix::hx_writer_exit(0);
        abort("word worker did not exit");
    }
    fd = channel[0];
    pid = child;
    true
}

fn submit(packet: const u8[:]) -> bool {
    pending = 0;
    answer.clear();
    if fd < 0 { return false; }
    if packet.len > MAX_PACKET || unix::hx_send(packet,fd) != packet.len {
        discard();
        return false;
    }
    true
}

fn cancel() {
    if pending > 0 { let _ = submit("C"); }
}

fn request(query: const u8[:], divisor: i64) -> bool {
    if query.len > MAX_PACKET-10 { cancel(); return false; }
    sequence++;
    var packet: u8[>..] = [];
    packet.push('Q');
    put_id(packet,sequence);
    packet.push(divisor as u8);
    packet.append(query);
    if !submit(packet) { return false; }
    pending = sequence;
    true
}

fn send_delta(old: const u8[:], fresh: const u8[:]) {
    if fd < 0 || old == fresh { return; }
    if old.len+fresh.len > MAX_PACKET-3 { discard(); return; }
    var packet: u8[>..] = [];
    packet.push('D');
    packet.push((old.len & 255) as u8);
    packet.push((old.len >> 8) as u8);
    packet.append(old);
    packet.append(fresh);
    let _ = submit(packet);
}

fn update(old: const u8[:], fresh: const u8[:], edits: const diff::Change[:] = []) {
    if invalid { return; }
    if pid < 0 { word_index::update(old,fresh,edits); return; }
    word_index::edited_windows(old,fresh,edits) { removed, inserted => send_delta(removed,inserted); };
}

fn adjust(text: const u8[:], delta: i64) {
    if invalid { return; }
    if pid < 0 { word_index::adjust(text,delta); }
    else if delta > 0 { send_delta("",text); }
    else { send_delta(text,""); }
}

// At most four 32 KiB packets are required for an answer. Drain a few
// stale ones as well, without starving terminal input.
fn receive() -> bool {
    reap(false);
    if fd < 0 { return false; }
    if unix::hx_poll(fd,-1,1,0) <= 0 { return false; }
    var packet: u8[32768] = [0;32768];
    for _ in 8 {
        let n = unix::hx_receive(packet[..],fd);
        if n == -11 { break; }
        if n < 9 { discard(); return false; }
        if pending == 0 || read_id(packet[..8]) != pending { continue; }
        if n-9 > RESPONSE_BYTES-answer.len { discard(); return false; }
        answer.append(packet[9..n]);
        if packet[8] != 0 {
            pending = 0;
            return true;
        }
    }
    false
}
