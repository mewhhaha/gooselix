// helix-view/src/handlers/word_index.rs and helix-core/src/fuzzy.rs.
// Persistent copy-on-write workers own disjoint parts of the dictionary.
// Each receives complete word windows, never references to mutable editor
// text. SOCK_SEQPACKET preserves the order of changes and prefix lookups.
// The parent merges sorted pages only for the current query.
namespace word_work;

import std;
import core.diff;
import lsp.storage;
import lsp.word_index;
import platform.linux;
import platform.worker;

let MAX_PACKET: i64 = 32768;
let ENTRY_BYTES: i64 = 25; // Menu score, provider score, frequency and label length.

struct Worker {
    pid: i64,
    fd: i64,
    ready: bool = false,
    data: svc_pool::Span = svc_pool::Span {},
    offset: i64 = 0,
    count: i64 = 0,
}

root struct Searchers {
    workers: Worker[>..] = [],
    invalid: bool = false,
    sequence: i64 = 0,
    pending: i64 = 0,
    answer: u8[>..] = [],
    found: Found[>..] = [],
    exited: i64[>..] = [],
}
var pool = Searchers {};
var responses = slice_pool<u8> {};
struct Found { raw: i64, a: i64, b: i64 }

fn active() -> bool { pool.workers.len > 0 }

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
        put_id(part, id);
        let end = min(labels.len, offset+MAX_PACKET-9);
        part.push(if end == labels.len { 1 } else { 0 });
        part.append(labels[offset..end]);
        loop {
            let rc = unix::hx_send(part, socket);
            if rc == part.len { break; }
            if unix::hx_poll(socket, -1, 1, 0) > 0 { return true; }
            if rc != -11 || unix::hx_poll(socket, -1, 4, 100) < 0 { return false; }
        }
        offset = end;
        if offset == labels.len { return true; }
    }
}

fn run(socket: i64) {
    var packet: u8[32768] = [0;32768];
    var batch: u8[>..] = [];
    loop {
        if unix::hx_poll(socket, -1, 1, -1) < 0 { return; }
        let n = unix::hx_receive(packet[..], socket);
        if n == -11 { continue; }
        if n <= 0 { return; }
        if packet[0] == 'C' { continue; }
        if packet[0] == 'D' && n >= 3 {
            let split_at = 3+(packet[1] as i64)+256*(packet[2] as i64);
            if split_at > n { return; }
            word_index::adjust(packet[3..split_at], -1);
            word_index::adjust(packet[split_at..n], 1);
            continue;
        }
        if packet[0] != 'Q' || n < 10 || packet[9] == 0 { return; }
        // An edit, a replacement lookup or an explicit cancellation
        // invalidates this generation. Skip obsolete ranking promptly.
        if unix::hx_poll(socket, -1, 1, 0) > 0 { continue; }
        batch.clear();
        word_index::ranked(packet[10..n], packet[9], socket) { item =>
            let label = word_index::label(item.slot);
            put_id(batch, item.score);
            put_id(batch, item.provider_score);
            put_id(batch, word_index::words.occurrences[item.slot]);
            batch.push(label.len as u8);
            batch.append(label);
        };
        if unix::hx_poll(socket, -1, 1, 0) > 0 { continue; }
        if !reply(socket, read_id(packet[1..9]), batch) { return; }
    }
}

fn stop(wait: bool = false) {
    for &worker in pool.workers {
        let _ = unix::hx_close(worker.fd);
        svc_pool::release(responses, worker.data);
        unix::retire_child(pool.exited, worker.pid);
    }
    unix::reap_children(pool.exited, wait || pool.exited.len >= 8);
    pool.workers.clear();
    pool.invalid = false;
    pool.pending = 0;
    pool.answer.clear();
    pool.found.clear();
}

// Dropping a change would leave a stale dictionary. Restart from the
// current snapshots on the next query if a write would block or an edit
// is too large for a packet. No waiting for a slow worker on input.
fn discard() {
    stop();
    pool.invalid = true;
}

fn start<F>(count: i64 = 1) -> bool {
    stop();
    // If a fork fails partway through, retire the partial dictionary
    // and try again with a single complete worker.
    for total in [clamp(count, 1, 4), 1] {
        for part in total {
            var channel: i32[1] = [-1];
            let child = unix::hx_writer_start(channel[..]);
            if child < 0 { break; }
            if child == 0 {
                let _ = unix::hx_worker_isolate(channel[0]);
                word_index::words.partitions = total;
                word_index::words.partition = part;
                F();
                run(channel[0]);
                unix::hx_writer_exit(0);
                abort("word worker did not exit");
            }
            pool.workers.push(Worker { pid: child, fd: channel[0], .. });
        }
        if pool.workers.len == total { return true; }
        stop();
        if total == 1 { break; }
    }
    return false;
}

fn submit(packet: const u8[:]) -> bool {
    pool.pending = 0;
    pool.answer.clear();
    pool.found.clear();
    if !active() { return false; }
    for &worker in pool.workers {
        if packet.len > MAX_PACKET || unix::hx_send(packet, worker.fd) != packet.len {
            discard();
            return false;
        }
        svc_pool::release(responses, worker.data);
        worker.ready = false;
        worker.offset = 0;
        worker.count = 0;
    }
    true
}

fn cancel() {
    if pool.pending > 0 { let _ = submit("C"); }
}

fn request(query: const u8[:], divisor: i64) -> bool {
    if query.len > MAX_PACKET-10 { cancel(); return false; }
    pool.sequence++;
    var packet: u8[>..] = [];
    packet.push('Q');
    put_id(packet, pool.sequence);
    packet.push(divisor as u8);
    packet.append(query);
    if !submit(packet) { return false; }
    pool.pending = pool.sequence;
    true
}

fn send_delta(old: const u8[:], fresh: const u8[:]) {
    if !active() || old == fresh { return; }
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
    if pool.invalid { return; }
    if !active() { word_index::update(old, fresh, edits); return; }
    word_index::edited_windows(old, fresh, edits) { removed, inserted => send_delta(removed, inserted); };
}

fn adjust(text: const u8[:], delta: i64) {
    if pool.invalid { return; }
    if !active() { word_index::adjust(text, delta); }
    else if delta > 0 { send_delta("", text); }
    else { send_delta(text, ""); }
}

// Compare just the heads of up to four sorted pages. No omitted entry
// can reach the global page if a full page precedes it in its own.
struct Entry { score: i64, raw: i64, frequency: i64, a: i64, b: i64 }

fn front(worker: const Worker&) -> Entry, bool {
    let response = svc_pool::view(responses, worker.data);
    let at = worker.offset;
    let a = at+ENTRY_BYTES;
    if a > worker.data.len || worker.count >= word_index::PAGE { return Entry {0, 0, 0, 0, 0}, false; }
    let b = a+response[a-1];
    if b <= a || b-a > 200 || b > worker.data.len { return Entry {0, 0, 0, 0, 0}, false; }
    let data = response[at..a];
    return Entry {read_id(data), read_id(data[8..]), read_id(data[16..]), a, b}, true;
}

fn first(i: i64, a: Entry, j: i64, b: Entry) -> bool {
    if a.score != b.score { return a.score > b.score; }
    if a.raw != b.raw { return a.raw < b.raw; }
    if a.frequency != b.frequency { return a.frequency > b.frequency; }
    word_index::alphabetic(svc_pool::view(responses, pool.workers[i].data)[a.a..a.b],
                           svc_pool::view(responses, pool.workers[j].data)[b.a..b.b])
}

fn merge() -> bool {
    var heads: Entry[4] = [Entry {0, 0, 0, 0, 0};4];
    for _ in word_index::PAGE {
        var next = -1;
        for &worker, i in pool.workers {
            if worker.offset == worker.data.len { continue; }
            if heads[i].b <= worker.offset {
                let item, ok = front(worker);
                if !ok { return false; }
                heads[i] = item;
            }
            if next < 0 || first(i, heads[i], next, heads[next]) { next = i; }
        }
        if next < 0 { break; }
        let worker .= pool.workers[next];
        let item = heads[next];
        pool.found.push(Found { item.raw, pool.answer.len, pool.answer.len+item.b-item.a });
        pool.answer.append(svc_pool::view(responses, worker.data)[item.a..item.b]);
        pool.answer.push(0);
        worker.offset = item.b;
        worker.count++;
    }
    true
}

// The menu ranks each filter again and breaks ties by the order of the
// provider, which sorts by its own score.
fn provider_order(out: u8[>..]&) {
    sort(pool.found) { x, y => if x.raw != y.raw { x.raw < y.raw } else { x.a < y.a } };
    for item in pool.found { out.append(pool.answer[item.a..item.b]); out.push(0); }
}

// Bound every polling turn, including responses superseded by later requests.
fn drain(worker: Worker&) -> bool {
    if unix::hx_poll(worker.fd, -1, 1, 0) <= 0 { return true; }
    var packet: u8[32768] = [0;32768];
    for _ in 8 {
        let n = unix::hx_receive(packet[..], worker.fd);
        if n == -11 { break; }
        if n < 9 { return false; }
        if pool.pending == 0 || read_id(packet[..8]) != pool.pending { continue; }
        if worker.ready || !svc_pool::reserve(responses, worker.data, worker.data.len+n-9, unix::document_limit()) {
            return false;
        }
        svc_pool::append(responses, worker.data, packet[9..n]);
        if packet[8] != 0 { worker.ready = true; break; }
    }
    true
}

fn receive() -> bool {
    unix::reap_children(pool.exited);
    if !active() { return false; }
    var complete = pool.pending > 0;
    for &worker in pool.workers {
        if !drain(worker) { discard(); return false; }
        if !worker.ready { complete = false; }
    }
    if !complete { return false; }
    if !merge() { discard(); return false; }
    pool.pending = 0;
    true
}
