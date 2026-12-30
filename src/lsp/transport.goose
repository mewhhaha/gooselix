// helix-lsp/src/transport.rs. Nonblocking I/O is pumped by the editor loop.
// A partially written frame must finish before the next header can be sent.
// Open, save, close and explicit requests are coalescing barriers.
namespace rpc;

import std;
import lsp.storage;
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

// Separate byte arenas keep large input frames and queued writes from
// competing with each other or the much smaller, long-lived client records.
var input_pool = slice_pool<u8> {};
var output_pool = slice_pool<u8> {};
var request_pool = slice_pool<Request> {};
var packet_pool = slice_pool<Packet> {};

struct Transport {
    handle: i64 = 0,
    seq: i64 = 0,
    timeout_ms: i64 = 20000,
    failed: bool = false,
    eof: bool = false,
    input: svc_pool::Span = svc_pool::Span {},
    consumed: i64 = 0,
    output: svc_pool::Span = svc_pool::Span {},
    packets: svc_pool::Span = svc_pool::Span {},
    pending: svc_pool::Span = svc_pool::Span {},
    next: i64 = 0,
}

fn packets(t: const Transport&) -> Packet[:] { svc_pool::view(packet_pool, t.packets) }
fn pending(t: const Transport&) -> Request[:] { svc_pool::view(request_pool, t.pending) }
fn output(t: const Transport&) -> u8[:] { svc_pool::view(output_pool, t.output) }
fn input(t: const Transport&) -> u8[:] { svc_pool::view(input_pool, t.input) }

fn now() -> i64 { clock_ns() / 1000000 }

fn disconnect(t: Transport&) {
    if t.handle > 0 { proc::close(t.handle); }
    t.handle = 0;
    svc_pool::release(request_pool, t.pending);
    svc_pool::release(packet_pool, t.packets);
    svc_pool::release(input_pool, t.input);
    svc_pool::release(output_pool, t.output);
    t.consumed = 0;
    t.next = 0;
    t.failed = false;
    t.eof = false;
}

// Flush every selected endpoint concurrently, ignoring late replies. The
// write timeout and process grace period are shared across this batch.
// After flush, allow a scheduling window for work already ahead of Exit
// (for example processing the last didSave/didClose). A peer closing the
// stream ends its wait immediately. No reply is required for shutdown.
struct Closing { wire: Transport&, launcher: i64 = 0 }

fn close_many(batch: Closing[:], grace: i64 = 100) {
    if batch.len == 0 { return; }
    var handles: i64[>..] = [];
    for entry in batch {
        if entry.wire.handle > 0 { handles.push(entry.wire.handle); }
        if entry.launcher > 0 { handles.push(entry.launcher); }
    }
    let limit = now() + 1000;
    var flushed = -1;
    var ignored: u8[>..] = [];
    while now() < limit {
        var open = false;
        var pending = false;
        var progress = false;
        for entry in batch {
            let t .= entry.wire;
            if t.handle <= 0 || t.failed || t.eof { continue; }
            if queued(t) {
                let previous = packets(t)[t.next];
                if !flush(t) { continue; }
                if queued(t) {
                    pending = true;
                    if packets(t)[t.next].pos != previous.pos { progress = true; }
                } else { progress = true; }
            }
            // Drain stdout and stderr together. A server may send enough
            // late output to block the final write into its stdin.
            ignored.clear();
            let n = proc::receive(t.handle, ignored);
            if n < 0 { t.eof = true; continue; }
            if n > 0 { progress = true; }
            open = true;
        }
        if !open { break; }
        if !pending && flushed < 0 { flushed = now(); }
        if flushed >= 0 && now() >= flushed + grace { break; }
        if !progress { sleep_ms(1); }
    }
    proc::close_many(handles);
    for entry in batch {
        entry.wire.handle = 0;
        disconnect(entry.wire);
    }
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
        let last = rpc::packets(t)[t.packets.len - 1];
        if last.snapshot && last.pos == last.start {
            svc_pool::resize(output_pool, t.output, last.start);
            svc_pool::resize(packet_pool, t.packets, t.packets.len - 1);
        }
    }
    if t.output.len > 2 * MAX_MESSAGE_BYTES { t.failed = true; return false; }
    let start = t.output.len;
    var header: u8[>..] = [];
    format(header, "Content-Length: ", body.len, "\r\n\r\n");
    svc_pool::resize(output_pool, t.output, start + header.len + body.len);
    rpc::output(t)[start..start + header.len].move_from(header);
    rpc::output(t)[start + header.len..].move_from(body);
    svc_pool::push(packet_pool, t.packets, Packet { start: start, pos: start, end: t.output.len, request: request,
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
    svc_pool::push(request_pool, t.pending, r);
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
        let r = rpc::pending(t)[i];
        if r.id != id { continue; }
        rpc::pending(t)[i] = rpc::pending(t)[t.pending.len - 1];
        svc_pool::resize(request_pool, t.pending, t.pending.len - 1);
        return r;
    }
    Request {}
}

fn cancel(t: Transport&, id: i64, send_cancel: bool = true) -> bool {
    if take_request(t, id).id == 0 { return false; }
    for i in t.next..t.packets.len {
        let p .= rpc::packets(t)[i];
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
        let request = rpc::pending(t)[i];
        if request.deadline > at { continue; }
        let _ = cancel(t, request.id, send_cancel);
        return request;
    }
    Request {}
}

fn compact(t: Transport&) {
    if !queued(t) {
        svc_pool::release(output_pool, t.output);
        svc_pool::release(packet_pool, t.packets);
        t.next = 0;
        return;
    }
    let shift = rpc::packets(t)[t.next].start;
    if shift < 65536 && t.next < 128 { return; }
    let len = t.output.len - shift;
    rpc::output(t)[..len].move_from(rpc::output(t)[shift..]);
    svc_pool::resize(output_pool, t.output, len);
    for i in t.packets.len - t.next {
        var p = rpc::packets(t)[i + t.next];
        p.start -= shift;
        p.pos -= shift;
        p.end -= shift;
        rpc::packets(t)[i] = p;
    }
    svc_pool::resize(packet_pool, t.packets, t.packets.len - t.next);
    t.next = 0;
}

fn flush(t: Transport&) -> bool {
    if t.handle <= 0 || t.failed { return false; }
    var budget = 256 * 1024;
    while queued(t) && budget > 0 {
        let packet = rpc::packets(t)[t.next];
        if packet.canceled { t.next++; continue; }
        let until = min(packet.end, packet.pos + budget);
        let sent = proc::try_send(t.handle, rpc::output(t)[packet.pos..until]);
        if sent < 0 { t.failed = true; return false; }
        if sent == 0 { break; }
        rpc::packets(t)[t.next].pos += sent;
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
    deferred.append(rpc::input(t)[t.consumed..]);
    svc_pool::replace(input_pool, t.input, deferred);
    t.consumed = 0;
    deferred.clear();
}

fn receive(t: Transport&, body: u8[>..]&) -> bool {
    body.clear();
    if t.handle <= 0 || t.failed { return false; }
    for cycle in 2 {
        let p, len = read_frame(rpc::input(t)[t.consumed..], t.eof);
        if p < 0 { t.failed = true; return false; }
        if p > 0 {
            let at = t.consumed + p;
            body.append(rpc::input(t)[at..at + len]);
            t.consumed = at + len;
            return true;
        }
        if t.eof || cycle > 0 { return false; }
        if t.consumed > 0 {
            let n = t.input.len - t.consumed;
            rpc::input(t)[..n].move_from(rpc::input(t)[t.consumed..]);
            svc_pool::resize(input_pool, t.input, n);
            if t.input.capacity > 262144 && n < 65536 {
                // Relinquish large idle buffers, including those from a burst of
                // responses followed by the beginning of a smaller message.
                if n == 0 { svc_pool::release(input_pool, t.input); }
                else {
                    let part = input_pool.items[t.input.at..t.input.at + t.input.capacity];
                    let _ = realloc_slice(input_pool, part, n);
                    t.input.capacity = n;
                }
            }
            t.consumed = 0;
        }
        var bytes: u8[>..] = [];
        let count = proc::receive(t.handle, bytes);
        if count > 0 { svc_pool::append(input_pool, t.input, bytes); }
        if count == 0 { return false; }
        if count < 0 { t.eof = true; }
    }
    false
}
