// The terminal shows text before its colors. While it draws a document it
// waits only briefly for a parser, and less once a key has arrived. The
// reply stays in the pipe until a later frame or command needs the parser.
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
// Most of a finished frame's replies serve the next one as well, such as the
// local variables of the document after a jump.
const KEPT_IDLE = 4194304;
const KEPT_COUNT = 256;

struct Question { key: i64 = 0, slot: i64 = 0, source: i64 = -1, since: i64 = 0 }

// The terminal, whose input ends a wait.
var input_fd: i64 = -1;
var patient: bool = false;
// A request did not get its reply in time. No others follow in this part
// of the frame, and the frame needs to be drawn again.
var stopped: bool = false;
var pending: bool = false;
var frame_serial: i64 = 0;
var waiting_since: i64 = 0;
var grace_ns: i64 = 0;
var limit_ns: i64 = 0;

// A frame can need many replies in turn. The next frame starts over, so
// keep what has arrived until one frame gets through all of them.
struct Kept { key: i64, start: i64, end: i64, frame: i64 }
var kept: Kept[>..] = [];
var kept_bytes: u8[>..] = [];
// A document that needs more than this makes one frame wait to the end.
var crowded: bool = false;

fn begin_frame() {
    frame_serial += 1;
    pending = false;
    waiting_since = 0;
}

fn end_frame() {
    if !pending {
        crowded = false;
        if kept.len <= KEPT_COUNT && kept_bytes.len <= KEPT_IDLE { return; }
    }
    // An edit or a jump leaves replies that nobody will ask for again.
    drop_replies(frame_serial);
    if !pending && kept_bytes.len > KEPT_IDLE { forget_replies(); }
}

fn forget_replies() {
    kept.clear();
    kept_bytes.clear();
    crowded = false;
}

fn drop_replies(oldest: i64) {
    var count = 0;
    var size = 0;
    for i in kept.len {
        let entry = kept[i];
        if entry.frame < oldest { continue; }
        let n = entry.end-entry.start;
        if size < entry.start { kept_bytes[size..size+n].move_from(kept_bytes[entry.start..entry.end]); }
        kept[count] = Kept { key: entry.key, start: size, end: size+n, frame: entry.frame };
        count += 1;
        size += n;
    }
    kept.pop_n(kept.len-count);
    kept_bytes.pop_n(kept_bytes.len-size);
}

// Every request until impatient() may leave its reply for a later frame.
// Input ends the wait after `grace` and nothing else before `limit`, both
// counted from the first request of the frame.
fn be_patient(revision: i64, grace: i64, limit: i64) {
    stopped = false;
    // Only a revision tells replies about different text apart.
    if input_fd < 0 || revision < 0 { return; }
    if waiting_since == 0 { waiting_since = clock_ns(); }
    patient = true;
    grace_ns = grace;
    limit_ns = if crowded { max(limit,REPLY_NS) } else { limit };
}

fn impatient() { patient = false; }

fn request_key(parts: const i64[:], ranges: const Span[:]) -> i64 {
    var hash: u64 = 14695981039346656037;
    hash = (hash ^ (generation as u64))*1099511628211;
    for n in parts { hash = (hash ^ (n as! u64))*1099511628211; hash = hash ^ (hash >> 29); }
    for span in ranges {
        hash = (hash ^ (span.start as u64))*1099511628211;
        hash = (hash ^ (span.end as u64))*1099511628211;
        hash = hash ^ (hash >> 29);
    }
    // Zero stands for a request without a key.
    (hash >> 2) as i64 + 1
}

fn recall(key: i64) -> bool {
    for &entry in kept {
        if entry.key != key { continue; }
        entry.frame = frame_serial;
        reply.clear();
        reply.append(kept_bytes[entry.start..entry.end]);
        return true;
    }
    false
}

fn keep_reply(key: i64) {
    if kept_bytes.len+reply.len > KEPT_BYTES { drop_replies(frame_serial); }
    if kept_bytes.len+reply.len > KEPT_BYTES { crowded = true; return; }
    let start = kept_bytes.len;
    kept_bytes.append(reply);
    kept.push(Kept { key: key, start: start, end: kept_bytes.len, frame: frame_serial });
}

fn reply_ready(p: const Parser&, other: i64, timeout: i64) -> i64 {
    unix::hx_poll(proc::children[p.handle-1].io,other,1,timeout)
}

// Wait for a reply as long as this frame may.
fn answered(p: Parser&) -> bool {
    while true {
        let now = clock_ns();
        let grace = waiting_since+grace_ns-now;
        let slow = now > p.asked.since+SLOW_NS;
        let left = if slow { 0 } else if grace > 0 { min(grace,waiting_since+limit_ns-now) } else { waiting_since+limit_ns-now };
        let ready = reply_ready(p,if grace > 0 { -1 } else { input_fd },max(0,(left+999999)/1000000));
        if ready > 0 && (ready & 1) != 0 { return true; }
        if now > p.asked.since+LOST_NS { discard(p,p.asked.source); return false; }
        if ready > 0 || left <= 0 {
            stopped = true;
            pending = true;
            return false;
        }
    }
    false
}

// A command of the terminal gives up on a slow parse without losing it.
fn answered_until(p: Parser&, deadline: i64) -> bool {
    while true {
        let left = deadline-clock_ns();
        if reply_ready(p,cancel_fd,max(0,(left+999999)/1000000)) > 0 { return true; }
        if left <= 0 { return false; }
    }
    false
}

// Take the reply to an earlier request, so that the parser is free.
fn settle(p: Parser&) -> bool {
    if !(if patient { answered(p) } else { answered_until(p,p.asked.since+PARSE_NS) }) { return false; }
    let key = p.asked.key;
    if finish(p) && key != 0 { keep_reply(key); }
    p.handle > 0
}

// Whether it is worth drawing a frame again that lacked a reply.
fn replies_arrived() -> bool {
    if !pending { return false; }
    var arrived = false;
    var busy = false;
    for &p in parsers {
        if p.handle <= 0 || p.asked.since == 0 { continue; }
        if reply_ready(p,-1,0) > 0 { let _ = settle(p); arrived = true; }
        else if clock_ns() > p.asked.since+LOST_NS { discard(p,p.asked.source); arrived = true; }
        else { busy = true; }
    }
    arrived || !busy
}
