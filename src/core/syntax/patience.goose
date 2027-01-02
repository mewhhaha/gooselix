// The terminal shows text before its colors. While it draws a document it
// waits only briefly for a parser. The reply stays in the pipe until a later
// frame or command needs the parser.
// Without a terminal, and for commands, every request waits for its reply.
namespace ts;
import std;
import platform.linux;
import platform.process;
import core.syntax.transport;

const REPLY_NS = 2000000000;
// Helix drops a parse after half a second, because it waits for it. Commands
// here wait as long, but the worker continues for the sake of the colors.
const PARSE_NS = 500000000;
const BACKGROUND_PARSE_NS = 2000000000;
const BACKGROUND_RETRY_NS = 60000000000;
// A reply that is this late is not about to arrive.
const SLOW_NS = 50000000;
// And one that takes much longer than a parse and a query never will.
const LOST_NS = 5000000000;
const KEPT_BYTES = 67108864;
// Some replies serve the next frames and commands as well, such as the local
// variables of the document after a jump. Up to this size nothing is dropped.
const KEPT_IDLE = 4194304;
const KEPT_COUNT = 256;

// The rest of a reply follows its first part at once, unless the worker is
// held up.
const FLOW_NS = 5000000;
const SEND_NS = 50000000;

struct Question {
    key: i64 = 0, slot: i64 = 0, source: i64 = -1, since: i64 = 0,
    size: i64 = 0, got: i64 = 0,    // bytes of the reply
    early: Early = Early {},        // what it can show before the reply
}

// The lines that a frame draws of a long text that is new to its parser. Their
// colors arrive ahead of the reply to the question. They are close to the
// final ones, but constructs that end far below are missing.
struct Early { from: i64 = 0, first: i64 = 0, past: i64 = 0 }

// Below this size a parse takes no longer than a few milliseconds.
const EARLY_SIZE = 65536;
const EARLY_ABOVE = 16384;

// Set in the process that draws on a terminal.
var interactive: bool = false;

// What the frame that is drawn, and the commands after it, wait for.
root struct FrameState {
    serial: i64 = 0,
    patient: bool = false,
    visible: Early = Early {},
    early_arrived: bool = false,    // since this frame began
    // A request did not get its reply in time. No others follow in this part
    // of the frame, and the frame needs to be drawn again.
    stopped: bool = false,
    pending: bool = false,
    postponed: bool = false,        // it has left work of its own to the next one
    since: i64 = 0,                 // the first request
    limit_ns: i64 = 0,
    wasted_ns: i64 = 0,             // by commands, since the last frame or reply
}
var frame = FrameState {};

// A frame can need many replies in turn. The next frame starts over, so
// keep what has arrived until one frame gets through all of them.
struct Kept { key: i64, start: i64, end: i64, frame: i64 }
root struct KeptReplies {
    entries: Kept[>..] = [],
    bytes: u8[>..] = [],
    // A document that needs more than this makes one frame wait to the end.
    crowded: bool = false,
}
var kept = KeptReplies {};

fn begin_frame() {
    frame.serial += 1;
    frame.pending = false;
    frame.postponed = false;
    frame.early_arrived = false;
    frame.since = 0;
    frame.wasted_ns = 0;
}

fn end_frame() {
    if !frame.pending { kept.crowded = false; }
    if kept.entries.len <= KEPT_COUNT && kept.bytes.len <= KEPT_IDLE { return; }
    // An edit or a jump leaves replies that nobody will ask for again.
    drop_replies(frame.serial);
    if !frame.pending && kept.bytes.len > KEPT_IDLE { forget_replies(); }
}

fn forget_replies() {
    kept.entries.clear();
    kept.bytes.clear();
    kept.crowded = false;
}

fn drop_replies(oldest: i64) {
    var count = 0;
    var size = 0;
    for i in kept.entries.len {
        let entry = kept.entries[i];
        if entry.frame < oldest { continue; }
        let n = entry.end-entry.start;
        if size < entry.start { kept.bytes[size..size+n].move_from(kept.bytes[entry.start..entry.end]); }
        kept.entries[count] = Kept { key: entry.key, start: size, end: size+n, frame: entry.frame };
        count += 1;
        size += n;
    }
    kept.entries.pop_n(kept.entries.len-count);
    kept.bytes.pop_n(kept.bytes.len-size);
}

// Every request until impatient() may leave its reply for a later frame.
// The limit counts from the first request of the frame. It draws these bytes
// of a document, if any.
fn be_patient(revision: i64, limit: i64, first: i64 = 0, past: i64 = 0) {
    frame.stopped = false;
    frame.visible = early_look(first, past);
    // Only a revision tells replies about different text apart.
    if !interactive || revision < 0 { return; }
    if frame.since == 0 { frame.since = clock_ns(); }
    frame.patient = true;
    frame.limit_ns = if kept.crowded { max(limit, REPLY_NS) } else { limit };
}

fn postpone() {
    frame.stopped = true;
    frame.pending = true;
    frame.postponed = true;
}

// The visible text has colors by now, and further replies only refine them.
fn hurry() { frame.limit_ns = 0; }

fn impatient() { frame.patient = false; }

// Definitions of local variables can be somewhat above the visible lines.
fn early_look(first: i64, past: i64) -> Early {
    Early { from: if first <= EARLY_ABOVE { 0 } else { first-4096 }, first: first, past: past }
}

// Early colors wait among the other replies until the final ones arrive.
fn early_key(language: i64, kind: Kind, revision: i64, size: i64, early: Early) -> i64 {
    request_key([language, slot(kind), early.first, early.past, revision, size, -1], no_ranges)
}

fn keep_early(p: Parser&, kind: Kind) {
    assemble(p.handle);
    let asked = p.asked;
    var error: u8[>..] = [];
    if !check_query(kind, error) { return; }
    p.loaded |= 1 << slot(kind);
    keep_reply(early_key(p.language, kind, asked.source, p.source_size, asked.early));
    frame.early_arrived = kind == Kind.Highlights;
}

fn request_key(parts: const i64[:], ranges: const Span[:], question: const u8[:] = "") -> i64 {
    var hash: u64 = 14695981039346656037;
    hash = (hash ^ (generation as u64))*1099511628211;
    for n in parts { hash = (hash ^ (n as! u64))*1099511628211; hash = hash ^ (hash >> 29); }
    for span in ranges {
        hash = (hash ^ (span.start as u64))*1099511628211;
        hash = (hash ^ (span.end as u64))*1099511628211;
        hash = hash ^ (hash >> 29);
    }
    for byte in question { hash = (hash ^ byte)*1099511628211; }
    // Zero stands for a request without a key.
    (hash >> 2) as i64 + 1
}

// Whether equal keys mean equal text. Commands profit too when the frame
// before has asked the same.
fn keyed(revision: i64, layer_id: i64) -> bool {
    interactive && (revision >= 0 || layer_id >= LASTING_LAYER)
}

fn recall(key: i64) -> bool {
    for &entry in kept.entries {
        if entry.key != key { continue; }
        entry.frame = frame.serial;
        reply.clear();
        reply.append(kept.bytes[entry.start..entry.end]);
        return true;
    }
    false
}

fn keep_reply(key: i64) {
    if !frame.patient && kept.entries.len >= KEPT_COUNT { return; }
    if kept.bytes.len+reply.len > KEPT_BYTES { drop_replies(frame.serial); }
    if kept.bytes.len+reply.len > KEPT_BYTES { kept.crowded = frame.patient; return; }
    let start = kept.bytes.len;
    kept.bytes.append(reply);
    kept.entries.push(Kept { key: key, start: start, end: kept.bytes.len, frame: frame.serial });
}

// Wait for the whole reply until the deadline, or as long as its parts keep
// arriving.
fn await_until(p: Parser&, deadline: i64) -> Arrival {
    var until = deadline;
    loop {
        let before = p.asked.got;
        let arrival = collect(p);
        if arrival != Arrival.Waiting || (frame.patient && frame.early_arrived) { return arrival; }
        let now = clock_ns();
        if p.asked.got > before { until = max(until, now+FLOW_NS); }
        if now >= until { return Arrival.Waiting; }
        let ready = unix::hx_poll(proc::children[p.handle-1].io, cancel_fd, 1, (until-now+999999)/1000000);
        if ready > 0 && (ready & 2) != 0 { return Arrival.Broken; }
    }
}

fn await_reply(p: Parser&) -> Arrival {
    if frame.patient { await_in_frame(p) } else if interactive { await_in_command(p) }
    else if await_until(p, p.asked.since+REPLY_NS) == Arrival.Complete { Arrival.Complete }
    else { Arrival.Broken }
}

fn await_in_frame(p: Parser&) -> Arrival {
    // A reply that an earlier frame has waited for doesn't hold up this one.
    let since = min(p.asked.since, frame.since);
    let arrival = await_until(p, min(p.asked.since+SLOW_NS, since+frame.limit_ns));
    if arrival != Arrival.Waiting { return arrival; }
    if clock_ns() > p.asked.since+LOST_NS { return Arrival.Broken; }
    frame.stopped = true;
    frame.pending = true;
    Arrival.Waiting
}

// A command of the terminal gives up on a slow parse without losing it. All
// commands before the next frame share this time, however many parsers they
// ask, so that a worker that does not answer cannot hold up the keys.
fn await_in_command(p: Parser&) -> Arrival {
    let start = clock_ns();
    let arrival = await_until(p, min(p.asked.since, start-frame.wasted_ns)+PARSE_NS);
    if arrival == Arrival.Waiting { frame.wasted_ns += clock_ns()-start; }
    arrival
}

// Take the reply to an earlier request, so that the parser is free.
fn settle(p: Parser&) -> bool {
    let arrival = await_reply(p);
    if arrival == Arrival.Waiting { return false; }
    let key = p.asked.key;
    if finish(p, arrival) && key != 0 { keep_reply(key); }
    p.handle > 0
}

// A frame that lacks a reply is drawn again as soon as that arrives.
fn watch_replies(w: unix::Wakeups&) {
    if !frame.pending { return; }
    if frame.postponed { w.timeout = 0; }
    for p in parsers { if p.handle > 0 && p.asked.since != 0 { unix::watch(w, proc::children[p.handle-1].io); } }
}

// Whether it is worth drawing a frame again that lacked a reply.
fn replies_arrived() -> bool {
    if retired.len > 0 { unix::reap_children(retired); }
    if !frame.pending { return false; }
    var changed = frame.postponed;
    var busy = false;
    for &p in parsers {
        if p.handle <= 0 || p.asked.since == 0 { continue; }
        let key = p.asked.key;
        let arrival = await_until(p, 0);
        if arrival == Arrival.Waiting && clock_ns() <= p.asked.since+LOST_NS { busy = true; continue; }
        if finish(p, arrival) && key != 0 { keep_reply(key); }
        changed = true;
    }
    changed || frame.early_arrived || !busy
}
