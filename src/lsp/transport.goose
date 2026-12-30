// helix-lsp/src/transport.rs. Nonblocking I/O is pumped by the editor loop.
// A partially written frame must finish before the next header can be sent.
// Open, save, close and explicit requests are coalescing barriers.
namespace rpc;

import std;
import os;
import platform.process;
import lsp.protocol;
import lsp.jsonrpc;
import lsp_types.notification;

struct Request {
    id: i64 = 0,
    method: u8[..96] = "",
    deadline: i64 = 0,
    version: i64 = -1,
    cursor: i64 = 0,
    context: i64 = 0,
    generation: i64 = 0,
    save: bool = false,
    target: i64 = -1,
}

struct Packet {
    start: i64, pos: i64, end: i64,
    request: i64 = 0,
    snapshot: bool = false,
    canceled: bool = false,
}

root struct Transport {
    handle: i64 = 0,
    seq: i64 = 0,
    timeout_ms: i64 = 20000,
    failed: bool = false,
    eof: bool = false,
    input: u8[>..] = [],
    consumed: i64 = 0,
    output: u8[>..] = [],
    packets: Packet[>..] = [],
    pending: Request[>..] = [],
    next: i64 = 0,
}

fn now() -> i64 { clock_ns() / 1000000 }

fn disconnect(t: Transport&) {
    if t.handle > 0 { proc::close(t.handle); }
    t.handle = 0;
    t.pending.clear();
    t.packets.clear();
    t.input.clear();
    t.output.clear();
    t.consumed = 0;
    t.next = 0;
    t.failed = false;
    t.eof = false;
}

fn start(t: Transport&, program: const u8[:], arguments: const u8[:], cwd: const u8[:]) -> bool {
    disconnect(t);
    t.handle = proc::spawn(program, arguments, cwd);
    return t.handle > 0;
}

fn queued(t: const Transport&) -> bool { t.next < t.packets.len }

fn enqueue(t: Transport&, body: const u8[:], request: i64 = 0, snapshot: bool = false) -> bool {
    if t.handle <= 0 || t.failed || t.eof || body.len > MAX_MESSAGE_BYTES { return false; }
    if snapshot && queued(t) {
        let last = t.packets[t.packets.len - 1];
        if last.snapshot && last.pos == last.start {
            t.output.resize(last.start, 0);
            t.packets.pop_n(1);
        }
    }
    if t.output.len > 2 * MAX_MESSAGE_BYTES { t.failed = true; return false; }
    let start = t.output.len;
    frame(t.output, body);
    t.packets.push(Packet { start: start, pos: start, end: t.output.len, request: request,
                            snapshot: snapshot, .. });
    true
}

fn register(t: Transport&, method: const u8[:], body: const u8[:], meta: Request) -> bool {
    if method.len > 96 || !enqueue(t, body, t.seq) { return false; }
    var r = meta;
    r.id = t.seq;
    r.method.clear();
    r.method.append(method);
    r.deadline = now() + t.timeout_ms;
    t.pending.push(r);
    true
}

fn request(t: Transport&, method: const u8[:], params: const u8[:], meta: Request = Request {}) -> i64 {
    t.seq++;
    var body: u8[>..] = [];
    message(body, method, params, t.seq);
    if !register(t, method, body, meta) { return -1; }
    t.seq
}

fn notification(t: Transport&, method: const u8[:], params: const u8[:], snapshot: bool = false) -> bool {
    var body: u8[>..] = [];
    message(body, method, params);
    enqueue(t, body, 0, snapshot)
}

fn reply(t: Transport&, id: json::Node?, result: const u8[:], code: i64 = 0) -> bool {
    var body: u8[>..] = [];
    response(body, id, result, code);
    enqueue(t, body)
}

fn take_request(t: Transport&, id: i64) -> Request {
    for i in t.pending.len {
        let r = t.pending[i];
        if r.id != id { continue; }
        t.pending[i] = t.pending[t.pending.len - 1];
        t.pending.pop_n(1);
        return r;
    }
    Request {}
}

fn cancel(t: Transport&, id: i64, send_cancel: bool = true) -> bool {
    if take_request(t, id).id == 0 { return false; }
    for i in t.next..t.packets.len {
        let p .= t.packets[i];
        if p.request == id && p.pos == p.start {
            p.canceled = true;
            return true;
        }
    }
    if send_cancel {
        var params: u8[>..] = [];
        format(params, "{\"id\":", id, "}");
        let _ = notification(t, lsp_notification::Cancel, params);
    }
    true
}

fn expire(t: Transport&, at: i64, send_cancel: bool = true) -> Request {
    for i in t.pending.len {
        let request = t.pending[i];
        if request.deadline > at { continue; }
        let _ = cancel(t, request.id, send_cancel);
        return request;
    }
    Request {}
}

fn compact(t: Transport&) {
    if !queued(t) {
        t.output.clear();
        t.packets.clear();
        t.next = 0;
        return;
    }
    let shift = t.packets[t.next].start;
    if shift < 65536 && t.next < 128 { return; }
    let len = t.output.len - shift;
    for i in len { t.output[i] = t.output[i + shift]; }
    t.output.resize(len, 0);
    for i in t.packets.len - t.next {
        var p = t.packets[i + t.next];
        p.start -= shift;
        p.pos -= shift;
        p.end -= shift;
        t.packets[i] = p;
    }
    t.packets.pop_n(t.next);
    t.next = 0;
}

fn flush(t: Transport&) -> bool {
    if t.handle <= 0 || t.failed { return false; }
    var budget = 256 * 1024;
    while queued(t) && budget > 0 {
        let packet = t.packets[t.next];
        if packet.canceled { t.next++; continue; }
        let until = min(packet.end, packet.pos + budget);
        let sent = proc::try_send(t.handle, t.output[packet.pos..until]);
        if sent < 0 { t.failed = true; return false; }
        if sent == 0 { break; }
        t.packets[t.next].pos += sent;
        budget -= sent;
        if packet.pos + sent == packet.end { t.next++; }
    }
    compact(t);
    true
}

// Read at most one packet at a time, retaining trailing bytes between frames.
// A synchronous editor operation may have to read past interactive
// responses. Return those frames to the front of the normal receive queue.
fn restore_input(t: Transport&, deferred: u8[>..]&) {
    if deferred.len == 0 { return; }
    deferred.append(t.input[t.consumed..]);
    t.input.clear();
    t.input.append(deferred);
    t.consumed = 0;
    deferred.clear();
}

fn receive(t: Transport&, body: u8[>..]&) -> bool {
    body.clear();
    if t.handle <= 0 || t.failed { return false; }
    for cycle in 2 {
        let p, len = read_frame(t.input[t.consumed..], t.eof);
        if p < 0 { t.failed = true; return false; }
        if p > 0 {
            let at = t.consumed + p;
            body.append(t.input[at..at + len]);
            t.consumed = at + len;
            return true;
        }
        if t.eof || cycle > 0 { return false; }
        if t.consumed > 0 {
            let n = t.input.len - t.consumed;
            for i in n { t.input[i] = t.input[i + t.consumed]; }
            t.input.resize(n, 0);
            t.consumed = 0;
        }
        let count = proc::receive(t.handle, t.input);
        if count == 0 { return false; }
        if count < 0 { t.eof = true; }
    }
    false
}
