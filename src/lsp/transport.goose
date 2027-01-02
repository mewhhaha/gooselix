// helix-lsp/src/transport.rs. Nonblocking I/O is pumped by the editor loop.
// A partially written frame must finish before the next header can be sent.
// Open, save, close and explicit requests are coalescing barriers.
namespace rpc;

import std;
import lsp.storage;
import os;
import platform.process;
import platform.linux;
import stdx.pool;
import lsp.protocol;
import term.application.diagnostic_batch;
import lsp.incoming;
import lsp.option_storage;
import lsp.diagnostic_rows;
import lsp.jsonrpc;
import lsp_types.notification;
import lsp_types.request;
import dap_types.lib;

// What the answer to a request is for, if the method alone does not say it. A
// refill adds to an incomplete list of completions. A hint only shows that
// there are code actions.
enum Purpose { Command, Automatic, Refill, Hint, Query, Pause, Refresh }

// One for a debug adapter has a command in place of a method. The subject is
// the number of the document, view, thread or other thing that it is about.
struct Request {
    id: i64 = 0,
    method: lsp::Method = lsp::Method.Initialize,
    command: dap_types::Command = dap_types::Command.Initialize,
    purpose: Purpose = Purpose.Command,
    subject: i64 = 0,
    deadline: i64 = 0,
    version: i64 = -1,
    cursor: i64 = 0,
    generation: i64 = 0,
    save: bool = false,
    target: i64 = -1,
}

enum Snapshot { Full, Open, Save, Replacement }

struct Packet {
    data: svc_pool::Span = svc_pool::Span {},
    pos: i64 = 0, request: i64 = 0, canceled: bool = false,
    // Only unsent full changes have a URI for coalescing. Other streamed
    // notifications carry their complete JSON prefix and form a barrier.
    uri: svc_pool::Span = svc_pool::Span {},
    prefix: svc_pool::Span = svc_pool::Span {}, kind: Snapshot = Snapshot.Full,
    text: svc_pool::Span = svc_pool::Span {},
    version: i64 = -1, offset: i64 = 0,
}

// Separate byte arenas keep large input frames and queued writes from
// competing with each other or the much smaller, long-lived client records.
var input_pool = slice_pool<u8> {};
var output_pool = slice_pool<u8> {};
var text_pool = slice_pool<u8> {};
let STREAM_THRESHOLD = 65536;

struct SharedText {
    span: svc_pool::Span, refs: i64,
    measured: i64 = 0, encoded: i64 = 0, stamp: i64 = 0,
}
var shared_texts: SharedText[>..] = [];
var request_pool = slice_pool<Request> {};
var packet_pool = slice_pool<Packet> {};

struct Transport {
    handle: i64 = 0,
    seq: i64 = 0,
    timeout_ms: i64 = 20000,
    failed: bool = false,
    eof: bool = false,
    // Nothing more is written. The peer sees the end of its input.
    sealed: bool = false,
    // The peer exited. Helix's documents keep such a server, which accepts
    // every message and fails every request.
    gone: bool = false,
    input: svc_pool::Span = svc_pool::Span {},
    consumed: i64 = 0,
    decode_ticket: i64 = 0,
    reports: diagnostic_batch::Batch = diagnostic_batch::Batch {},
    more_output: bool = false,
    output_size: i64 = 0,
    packets: svc_pool::Span = svc_pool::Span {},
    pending: svc_pool::Span = svc_pool::Span {},
    next: i64 = 0,
}

fn packets(t: const Transport&) -> Packet[:] { svc_pool::view(packet_pool, t.packets) }
fn pending(t: const Transport&) -> Request[:] { svc_pool::view(request_pool, t.pending) }
fn packet_data(p: Packet) -> const u8[:] { svc_pool::view(output_pool, p.data) }
fn input(t: const Transport&) -> u8[:] { svc_pool::view(input_pool, t.input) }

fn now() -> i64 { clock_ns() / 1000000 }

fn streaming(p: Packet) -> bool { p.uri.len > 0 || p.prefix.len > 0 }

fn release_text(text: svc_pool::Span&) {
    if text.len >= STREAM_THRESHOLD {
        for &entry, i in shared_texts {
            if entry.span.at != text.at { continue; }
            entry.refs--;
            if entry.refs > 0 { text = svc_pool::Span {}; return; }
            shared_texts[i] = shared_texts[shared_texts.len - 1];
            shared_texts.pop_n(1);
            break;
        }
    }
    svc_pool::release(text_pool, text);
}

// Editor revisions are globally unique across documents and retain their
// identity over focus changes. Only the editor supplies a positive stamp.
// For callers without one, and when the pool is tight, compare exact bytes.
// A pending disk write already holds a reference to its immutable span.
fn store_text(dest: svc_pool::Span&, text: const u8[:], stamp: i64 = 0,
              retained: svc_pool::Span = svc_pool::Span {}) -> bool {
    if dest.len >= STREAM_THRESHOLD || text.len >= STREAM_THRESHOLD ||
       text.len > dest.capacity || text.len < dest.capacity / 2 { release_text(dest); }
    let fits = pooled::fits(text_pool, text.len, unix::document_limit(), dest.at, dest.capacity);
    if text.len >= STREAM_THRESHOLD {
        if stamp > 0 || retained.len != 0 {
            for &entry in shared_texts {
                if entry.span.len != text.len { continue; }
                if (stamp > 0 && entry.stamp == stamp) || (retained.len == text.len && retained.at == entry.span.at) {
                    entry.refs++;
                    dest = entry.span;
                    return true;
                }
            }
        }
        for &entry in shared_texts {
            if entry.span.len != text.len || (fits && stamp > 0 && entry.stamp > 0) { continue; }
            let saved = svc_pool::view(text_pool, entry.span);
            // Common edits touch the final line. Reject a different tail
            // before comparing a large equal prefix from the beginning.
            if saved[saved.len-64..] != text[text.len-64..] || saved != text { continue; }
            entry.refs++;
            if stamp > 0 { entry.stamp = stamp; }
            dest = entry.span;
            return true;
        }
    }
    if !fits { return false; }
    svc_pool::replace(text_pool, dest, text);
    if text.len >= STREAM_THRESHOLD { shared_texts.push(SharedText { span: dest, refs: 1, stamp: stamp, .. }); }
    true
}

fn discard_snapshot(t: Transport&, p: Packet&) {
    t.output_size -= p.uri.len + p.prefix.len + p.text.len;
    svc_pool::release(output_pool, p.uri);
    svc_pool::release(output_pool, p.prefix);
    release_text(p.text);
}

fn discard_packet(t: Transport&, p: Packet&) {
    t.output_size -= p.data.len;
    svc_pool::release(output_pool, p.data);
    discard_snapshot(t, p);
}

fn rewind_decode(t: Transport&) {
    if t.decode_ticket == 0 { return; }
    svc::discard_options(t.decode_ticket);
    svc::discard_table(t.decode_ticket);
    incoming::release(t.decode_ticket);
    t.decode_ticket = 0;
}

fn disconnect(t: Transport&) {
    t.reports = diagnostic_batch::Batch {};
    rewind_decode(t);
    t.more_output = false;
    if t.handle > 0 { proc::close(t.handle); }
    t.handle = 0;
    svc_pool::release(request_pool, t.pending);
    for i in t.next..t.packets.len { discard_packet(t, rpc::packets(t)[i]); }
    svc_pool::release(packet_pool, t.packets);
    svc_pool::release(input_pool, t.input);
    t.consumed = 0;
    t.next = 0;
    t.failed = false;
    t.eof = false;
    t.sealed = false;
    t.gone = false;
}

fn abandon(t: Transport&) {
    disconnect(t);
    t.gone = true;
}

fn attached(t: const Transport&) -> bool { t.handle > 0 || t.gone }

// Flush every selected endpoint concurrently, ignoring late replies. The
// write timeout and process grace period are shared across this batch.
// After flush, allow a scheduling window for work already ahead of Exit
// (for example processing the last didSave/didClose). A peer closing the
// stream ends its wait immediately. No reply is required for shutdown.
struct Closing { wire: Transport&, launcher: i64 = 0, sealed: bool = false }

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
        for &entry in batch {
            let t .= entry.wire;
            if t.handle <= 0 || t.failed || t.eof { continue; }
            if queued(t) {
                let previous = packets(t)[t.next];
                if !flush(t) { continue; }
                if queued(t) {
                    pending = true;
                    let current = packets(t)[t.next];
                    if t.more_output || current.pos != previous.pos || current.offset != previous.offset { progress = true; }
                } else { progress = true; }
            }
            // No packets can follow Exit or Disconnect. Signal EOF as
            // soon as this endpoint's final byte is out, even if another
            // server is blocked. Continue draining replies until it exits.
            if !entry.sealed && !queued(t) {
                proc::close_input(t.handle);
                entry.sealed = true;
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

// Both clients resolve the command with the editor's PATH, and the program
// sees the path as its own name. `variables` are NUL-terminated assignments.
fn start(t: Transport&, program: const u8[:], arguments: const u8[:], cwd: const u8[:],
         variables: const u8[:] = "") -> bool {
    disconnect(t);
    var executable: u8[>..] = [];
    if !proc::which(program, executable) { t.handle = -2; return false; } // ENOENT
    t.handle = proc::spawn(executable, arguments, cwd, false, proc::Mode.Program, variables);
    return t.handle > 0;
}

fn seal(t: Transport&) {
    if t.sealed || t.handle <= 0 { return; }
    for i in t.next..t.packets.len { discard_packet(t, rpc::packets(t)[i]); }
    t.next = t.packets.len;
    proc::close_input(t.handle);
    t.sealed = true;
}

fn queued(t: const Transport&) -> bool { t.next < t.packets.len }

fn enqueue(t: Transport&, body: const u8[:], request: i64 = 0) -> bool {
    if t.gone { return true; }
    if t.sealed || t.handle <= 0 || t.failed || t.eof { return false; }
    var header: u8[>..] = [];
    format(header, "Content-Length: ", body.len, "\r\n\r\n");
    var p = Packet { request: request, .. };
    let limit = unix::document_limit();
    if !svc_pool::reserve(packet_pool, t.packets, t.packets.len + 1, limit / 192) ||
       !svc_pool::reserve(output_pool, p.data, header.len + body.len, limit) { t.failed = true; return false; }
    p.data.len = header.len + body.len;
    svc_pool::view(output_pool, p.data)[..header.len].move_from(header);
    svc_pool::view(output_pool, p.data)[header.len..].move_from(body);
    t.output_size += p.data.len;
    svc_pool::push(packet_pool, t.packets, p);
    true
}

// helix-lsp::transport::Sender::full_document_change. A burst can span
// multiple documents. Replace only a pending snapshot with the same URI
// and preserve that URI's original position relative to its neighbors.
// Ordinary messages and already-started frames are ordering barriers.
fn queue_text(t: Transport&, uri: const u8[:], version: i64, text: const u8[:],
              kind: Snapshot, prefix: const u8[:], stamp: i64 = 0,
              retained: svc_pool::Span = svc_pool::Span {}) -> bool {
    if t.gone { return true; }
    if t.sealed || t.handle <= 0 || t.failed || t.eof { return false; }
    var target = -1;
    var i = t.packets.len;
    while kind == Snapshot.Full && i > t.next {
        i--;
        let p = rpc::packets(t)[i];
        if p.uri.len == 0 || p.data.len > 0 { break; }
        if svc_pool::view(output_pool, p.uri) == uri { target = i; break; }
    }
    if target < 0 {
        let limit = unix::document_limit();
        var packet = Packet { kind: kind, .. };
        if !svc_pool::reserve(packet_pool, t.packets, t.packets.len + 1, limit / 192) ||
           !pooled::fits(output_pool, uri.len + prefix.len, limit) { t.failed = true; return false; }
        if kind == Snapshot.Full { svc_pool::replace(output_pool, packet.uri, uri); }
        else { svc_pool::replace(output_pool, packet.prefix, prefix); }
        t.output_size += packet.uri.len + packet.prefix.len;
        target = t.packets.len;
        svc_pool::push(packet_pool, t.packets, packet);
    }
    let p .= rpc::packets(t)[target];
    let previous = p.text.len;
    let ok = store_text(p.text, text, stamp, retained);
    t.output_size += p.text.len - previous;
    if !ok { t.failed = true; return false; }
    p.version = version;
    true
}

fn full_change(t: Transport&, uri: const u8[:], version: i64, text: const u8[:], stamp: i64 = 0) -> bool {
    uri.len > 0 && queue_text(t, uri, version, text, Snapshot.Full, "", stamp)
}

// The caller supplies the params up to and including the colon before
// the last text field. The transport writes both quotes around the value.
fn text_notification(t: Transport&, kind: Snapshot, method: lsp::Notification, params: const u8[:],
                     text: const u8[:], stamp: i64 = 0,
                     retained: svc_pool::Span = svc_pool::Span {}) -> bool {
    var prefix: u8[>..] = [];
    message(prefix, lsp::wire_name(method), params);
    prefix[prefix.len - 1] = '"';
    queue_text(t, "", -1, text, kind, prefix, stamp, retained)
}

// Content-Length cannot be emitted until every escape has been counted.
// The shared revision is immutable, so the second server or a subsequent
// didSave can reuse the measured length without rescanning the file.
fn snapshot_size(span: svc_pool::Span, deadline_ns: i64) -> i64 {
    let text = svc_pool::view(text_pool, span);
    if text.len < STREAM_THRESHOLD { return escaped_len(text); }
    for &entry in shared_texts {
        if entry.span.at != span.at { continue; }
        while entry.measured < text.len {
            let end = min(text.len, entry.measured + STREAM_THRESHOLD);
            entry.encoded += escaped_len(text[entry.measured..end]);
            entry.measured = end;
            if deadline_ns >= 0 && end < text.len && clock_ns() >= deadline_ns { return -1; }
        }
        return entry.encoded;
    }
    escaped_len(text)
}

fn fill_snapshot(t: Transport&, p: Packet&, deadline_ns: i64 = -1) -> bool {
    let text = svc_pool::view(text_pool, p.text);
    let suffix = if p.kind == Snapshot.Open { "\"}}}" }
                 else if p.kind == Snapshot.Save { "\"}}" } else { "\"}]}}" };
    var result: u8[>..] = [];
    if p.offset == 0 {
        let encoded = snapshot_size(p.text, deadline_ns);
        if encoded < 0 { t.more_output = true; return true; }
        var prefix: u8[>..] = [];
        if p.prefix.len > 0 { prefix.append(svc_pool::view(output_pool, p.prefix)); }
        else {
            prefix.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":");
            json::format_string(prefix, svc_pool::view(output_pool, p.uri));
            if p.version >= 0 { format(prefix, ",\"version\":", p.version); }
            prefix.append("},\"contentChanges\":[{\"text\":\"");
        }
        let length = prefix.len + encoded + suffix.len;
        format(result, "Content-Length: ", length, "\r\n\r\n");
        result.append(prefix);
    }
    let past = min(p.offset + 32768, text.len);
    write_escaped(result, text[p.offset..past]);
    p.offset = past;
    if past == text.len {
        result.append(suffix);
        discard_snapshot(t, p);
    }
    if !svc_pool::reserve(output_pool, p.data, result.len, unix::document_limit()) {
        t.failed = true;
        return false;
    }
    t.output_size += result.len - p.data.len;
    svc_pool::replace(output_pool, p.data, result);
    p.pos = 0;
    true
}

fn register(t: Transport&, body: const u8[:], meta: Request) -> bool {
    if !svc_pool::reserve(request_pool, t.pending, t.pending.len + 1, unix::document_limit() / 256) {
        t.failed = true;
        return false;
    }
    if !enqueue(t, body, t.seq) { return false; }
    var r = meta;
    r.id = t.seq;
    r.deadline = now() + t.timeout_ms;
    svc_pool::push(request_pool, t.pending, r);
    true
}

fn request(t: Transport&, method: lsp::Method, params: const u8[:], meta: Request = Request {}) -> i64 {
    if params.len > unix::document_limit() - 1024 { return -1; }
    t.seq++;
    var body: u8[>..] = [];
    message(body, lsp::wire_name(method), params, t.seq);
    var r = meta;
    r.method = method;
    if !register(t, body, r) { return -1; }
    t.seq
}

fn notification(t: Transport&, method: lsp::Notification, params: const u8[:]) -> bool {
    if params.len > unix::document_limit() - 1024 { return false; }
    var body: u8[>..] = [];
    message(body, lsp::wire_name(method), params);
    enqueue(t, body)
}

fn reply(t: Transport&, id: json::WireNode?, result: const u8[:], code: i64 = 0) -> bool {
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
        if p.request == id && p.pos == 0 {
            // Drop this request's parameters even if an earlier partial
            // write is stalled. Keep its barrier in the packet order.
            discard_packet(t, p);
            p.canceled = true;
            return true;
        }
    }
    if send_cancel {
        var params: u8[>..] = [];
        format(params, "{\"id\":", id, "}");
        let _ = notification(t, lsp::Notification.Cancel, params);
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
        svc_pool::release(packet_pool, t.packets);
        t.next = 0;
        return;
    }
    if t.next < 128 { return; }
    let remaining = t.packets.len - t.next;
    rpc::packets(t)[..remaining].move_from(rpc::packets(t)[t.next..]);
    svc_pool::resize(packet_pool, t.packets, remaining);
    t.next = 0;
}

fn flush(t: Transport&, deadline_ns: i64 = -1) -> bool {
    if t.handle <= 0 || t.failed { return false; }
    t.more_output = false;
    if !queued(t) { return true; }
    let deadline = if deadline_ns >= 0 { deadline_ns } else { clock_ns() + 2500000 };
    var budget = 256 * 1024;
    while queued(t) && budget > 0 {
        let p .= rpc::packets(t)[t.next];
        if p.canceled { t.next++; continue; }
        if streaming(p) && p.pos == p.data.len {
            if !fill_snapshot(t, p, deadline) { return false; }
            if t.more_output { break; }
        }
        let until = min(p.data.len, p.pos + budget);
        let sent = proc::try_send(t.handle, packet_data(p)[p.pos..until]);
        if sent < 0 { t.failed = true; return false; }
        if sent == 0 { break; }
        p.pos += sent;
        budget -= sent;
        if p.pos == p.data.len && !streaming(p) {
            discard_packet(t, p);
            t.next++;
        }
        if budget == 0 || clock_ns() >= deadline {
            t.more_output = queued(t);
            break;
        }
    }
    compact(t);
    true
}

fn watch(t: const Transport&, reading: bool, out: i64[>..]&) {
    if t.handle <= 0 || t.failed || t.eof { return; }
    let events = (if reading { unix::POLL_IN } else { 0 }) | (if queued(t) { unix::POLL_OUT } else { 0 });
    // A descriptor without events still reports that its other end is closed.
    if events != 0 { out.push(unix::poll_item(proc::children[t.handle - 1].io, events)); }
}

// Read at most one packet at a time, retaining trailing bytes between frames.
// A synchronous editor operation may have to read past interactive
// responses. Return those frames to the front of the normal receive queue.
fn restore_input(t: Transport&, deferred: u8[>..]&) {
    if deferred.len == 0 { return; }
    t.reports = diagnostic_batch::Batch {};
    rewind_decode(t);
    if !svc_pool::reserve(input_pool, t.input, deferred.len + t.input.len - t.consumed, unix::document_limit()) {
        t.failed = true;
        return;
    }
    deferred.append(rpc::input(t)[t.consumed..]);
    svc_pool::replace(input_pool, t.input, deferred);
    t.consumed = 0;
    deferred.clear();
}

// Expose the next packet without consuming it. Ownership of the raw bytes
// stays with this transport, including when input_pool is compacted while
// a different server is being read.
fn frame_range(t: Transport&) -> i64, i64 {
    if t.handle <= 0 || t.failed { return -1, 0; }
    // Match flush's 256 KiB budget. One read per editor tick otherwise
    // makes large workspace edits slower than a server's request timeout.
    for cycle in 9 {
        // Leave headroom for the header and the trailing part of one
        // read, which may contain the beginning of the next message.
        let limit = unix::document_limit();
        let p, len = read_frame(rpc::input(t)[t.consumed..], t.eof, limit - MAX_HEADER_BYTES - 32768);
        if p < 0 { t.failed = true; return -1, 0; }
        if p > 0 { return t.consumed + p, len; }
        if t.eof || cycle == 8 { return -1, 0; }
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
        if count > 0 {
            if !svc_pool::append_within(input_pool, t.input, bytes, unix::document_limit()) {
                t.failed = true;
                return -1, 0;
            }
        }
        if count == 0 { return -1, 0; }
        if count < 0 { t.eof = true; }
    }
    return -1, 0;
}

// A blocking request may temporarily take over a channel between polls.
// The partially parsed packet is still first in input and can be replayed.
fn receive(t: Transport&, body: u8[>..]&) -> bool {
    t.reports = diagnostic_batch::Batch {};
    body.clear();
    rewind_decode(t);
    let at, len = frame_range(t);
    if at < 0 { return false; }
    let payload = rpc::input(t)[at..at + len];
    if !fits_nodes(payload, unix::document_limit() / 64) { t.failed = true; return false; }
    body.append(payload);
    t.consumed = at + len;
    true
}
