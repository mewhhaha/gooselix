// The text of the active document. Small ones are one run of bytes. An edit
// in a large one divides it: everything up to some lines behind the edit
// stays one plain slice, the front, and the rest follows in pieces. Typing
// then moves a few kilobytes wherever the cursor is. The pieces come back
// into place once something reads past the front.
//
// Bytes of the front never move unless the text changes, so a slice of it
// stays valid while later lines join it.
namespace hx;
import std;
import core.graphemes;
import core.line_ending;
import core.line_index;
import core.selection;
import core.transaction;

const LARGE_TEXT = 1024*1024;
// Free bytes before a large text. An edit close to its start uses them.
const HEAD_ROOM = 8192;
// The front reaches this far past an edit, and can grow as much.
const REACH = 64*1024;
// Moving the bytes between two edits is cheaper than another piece.
const CLOSE_BY = 16*1024;
// With more edits or cursors than this, the whole text is one run.
const MANY_EDITS = 1024;
const MAX_PIECES = 8192;
const MAX_SPARE = 4*1024*1024;

// LEFT counts the bytes from here to the end of the text. Edits before a
// piece do not change it.
struct Piece { from: i64, len: i64, left: i64, spare: bool = false }

// A large text stays where it is when another document becomes active.
// There is room for a few of them.
const SLOTS = 4;
root struct Slots {
    // Free space, the front, free space and the pieces that are not SPARE.
    first: u8[>..] = [], second: u8[>..] = [], third: u8[>..] = [], last: u8[>..] = [],
    // The line indexes of parked texts.
    first_lines: LineBoundary[>..] = [], second_lines: LineBoundary[>..] = [],
    third_lines: LineBoundary[>..] = [], last_lines: LineBoundary[>..] = [],
}
var slots = Slots {};

inline fn slot_bytes(i: i64) -> u8[>..]& {
    match i { 0 => slots.first, 1 => slots.second, 2 => slots.third, _ => slots.last }
}

fn slot_lines(i: i64) -> LineBoundary[>..]& {
    match i { 0 => slots.first_lines, 1 => slots.second_lines, 2 => slots.third_lines, _ => slots.last_lines }
}

struct ParkedText {
    start: i64 = 0,
    size: i64 = 0,
    revision: i64 = -1, // of the line index
    used: bool = false,
    // The services read this text as the snapshot of an inactive document.
    shared: bool = false,
}
var parked = [ParkedText {};SLOTS];

root struct LiveText {
    slot: i64 = 0,
    start: i64 = 0,
    front: i64 = 0,
    size: i64 = 0,
    limit: i64 = 0,
    // The piece behind the front is the last one.
    rest: Piece[>..] = [],
    found: i64 = 0,                 // where piece_at() found a byte last
    spare: u8[>..] = [],
    // Bytes of SPARE that the pieces used when it was packed last.
    packed: i64 = 0,
    // What lines_around() returns if no run of bytes has all of it.
    lines: u8[>..] = [],
    // Texts below this size stay in one run.
    divide_at: i64 = LARGE_TEXT,
}

// The text of the active document.
var live = LiveText {};

// A slot that no document needs, or -1.
fn free_slot() -> i64 {
    for text, i in parked { if i != live.slot && !text.used { return i; } }
    -1
}

// Keep the active text in its slot, which is the result. Another one has to
// become active next.
fn park_text(revision: i64) -> i64 {
    let size = whole_text(live).len;
    let text .= parked[live.slot];
    text.start = live.start;
    text.size = size;
    text.used = true;
    text.revision = copy_lines(slot_lines(live.slot), size, revision);
    live.slot
}

// The text in a slot that has not been edited since it was put there.
fn slot_text(i: i64) -> const u8[:] { slot_bytes(i)[parked[i].start..parked[i].start+parked[i].size] }

// Read a text into the free space of a slot, START bytes from its beginning.
fn adopt_slot(i: i64, start: i64, limit: i64) {
    parked[i].start = start;
    parked[i].size = slot_bytes(i).len-start;
    if i == live.slot { adopt_bytes(live, start, limit); }
}

// An inactive document has its text in this slot, without a line index.
fn hold_slot(i: i64) {
    parked[i].used = true;
    parked[i].revision = -1;
}

fn use_slot(i: i64) {
    live.slot = i;
    if !parked[i].used { return; }
    parked[i].used = false;
    adopt_bytes(live, parked[i].start, live.limit);
    restore_lines(slot_lines(i), live.size, parked[i].revision);
}

fn head_room(size: i64, limit: i64) -> i64 {
    if size < LARGE_TEXT { 0 } else { min(HEAD_ROOM, max(0, limit-size)) }
}

fn load_text(d: LiveText&, text: const u8[:], limit: i64) {
    let start = head_room(text.len, limit);
    let bytes .= slot_bytes(d.slot);
    bytes.clear();
    bytes.resize(start, 0);
    bytes.append(text);
    adopt_bytes(d, start, limit);
}

// The slot has the text behind START free bytes.
fn adopt_bytes(d: LiveText&, start: i64, limit: i64) {
    d.start = start;
    d.front = slot_bytes(d.slot).len-start;
    d.size = d.front;
    d.limit = limit;
    d.rest.clear();
    d.spare.clear();
    d.packed = 0;
}

inline fn front_text(d: const LiveText&) -> const u8[:] { slot_bytes(d.slot)[d.start..d.start+d.front] }

fn whole_text(d: LiveText&) -> const u8[:] {
    if d.rest.len > 0 { extend_front(d, d.size); }
    front_text(d)
}

inline fn live_text() -> const u8[:] { whole_text(live) }

// A plain slice of the text from its start past the line of POS. Unless it
// is the whole text, it ends with a line break.
inline fn text_through(d: LiveText&, pos: i64) -> const u8[:] {
    if d.rest.len > 0 && pos >= d.front { extend_front(d, min(pos+REACH, d.size)); }
    front_text(d)
}

inline fn piece_bytes(d: const LiveText&, p: Piece) -> const u8[:] {
    if p.spare { d.spare[p.from..p.from+p.len] } else { slot_bytes(d.slot)[p.from..p.from+p.len] }
}

fn first_part(p: Piece, len: i64) -> Piece { Piece { from: p.from, len: len, left: p.left, spare: p.spare } }
fn without(p: Piece, len: i64) -> Piece {
    Piece { from: p.from+len, len: p.len-len, left: p.left-len, spare: p.spare }
}

// Let the front take in the lines through POS. Callers can hold slices of it,
// so this may only extend the arrays.
fn extend_front(d: LiveText&, pos: i64) {
    var taken: Piece[>..] = [];
    var end = d.front;
    while d.rest.len > 0 {
        let p = d.rest.pop();
        let past = next_line(piece_bytes(d, p), clamp(pos-end, 0, p.len));
        let complete = piece_bytes(d, p)[past-1] == '\n' && end+past > pos;
        taken.push(first_part(p, past));
        end += past;
        if past < p.len { d.rest.push(without(p, past)); }
        if complete { break; }
    }
    clear_space(d, d.start+end);
    let bytes .= slot_bytes(d.slot);
    while bytes.len < d.start+end { bytes.push(0); }
    place(d, taken);
    d.front = end;
}

// Move pieces to the end of the front in their order. Those that go left
// can only cover each other's old places in ascending order, and those that
// go right in descending order.
fn place(d: LiveText&, pieces: const Piece[:]) {
    let bytes .= slot_bytes(d.slot);
    var at = d.start+d.front;
    for p in pieces {
        if !p.spare && p.from > at { bytes[at..at+p.len].move_from(piece_bytes(d, p)); }
        at += p.len;
    }
    for i in pieces.len {
        let p = pieces[pieces.len-1-i];
        at -= p.len;
        if !p.spare && p.from < at { bytes[at..at+p.len].move_from(piece_bytes(d, p)); }
    }
    for p in pieces {
        if p.spare { bytes[at..at+p.len].move_from(piece_bytes(d, p)); }
        at += p.len;
    }
}

// Give the front room up to END. Pieces in the way move to SPARE, with some more
// bytes so that this is rare.
fn clear_space(d: LiveText&, end: i64) {
    var i = d.rest.len-1;
    while i >= 0 {
        let p = d.rest[i];
        if p.spare { i--; continue; }
        if p.from >= end { return; }
        let len = min(p.len, end+REACH-p.from);
        let at = d.spare.len;
        d.spare.append(piece_bytes(d, p)[..len]);
        if i+1 < d.rest.len && d.rest[i+1].spare && d.rest[i+1].from+d.rest[i+1].len == at {
            d.rest[i+1].len += len;
            d.rest[i] = without(p, len);
        } else {
            d.rest[i] = Piece { from: at, len: len, left: p.left, spare: true };
            if len < p.len { insert_piece(d, i, without(p, len)); }
        }
        if len < p.len { return; }
        if d.rest[i].len == 0 { remove_piece(d, i); }
        i--;
    }
}

fn insert_piece(d: LiveText&, at: i64, p: Piece) {
    d.rest.push(p);
    d.rest[at+1..].move_from(d.rest[at..d.rest.len-1]);
    d.rest[at] = p;
}

fn remove_piece(d: LiveText&, at: i64) {
    d.rest[at..d.rest.len-1].move_from(d.rest[at+1..]);
    d.rest.pop_n(1);
}

fn cut_front(d: LiveText&, at: i64) {
    if at == d.front { return; }
    d.rest.push(Piece { from: d.start+at, len: d.front-at, left: d.size-at });
    d.front = at;
}

// How many edits to apply within the front, and where it will end. The edits
// behind it belong to the other pieces.
fn divide_edits(d: LiveText&, edits: const Edit[:]) -> i64, i64 {
    if edits[0].start >= d.front && d.rest.len > 0 { return 0, d.front; }
    var n = 1;
    var last = edits[0].end;
    loop {
        let text = text_through(d, last);
        let end = next_line(text, last+REACH);
        if n == edits.len { return n, end; }
        let next = edits[n].start;
        if next-last > CLOSE_BY {
            let cut = if end <= next && text[end-1] == '\n' { end } else { line_start(text, next) };
            if cut > last { return n, cut; }
        }
        last = edits[n].end;
        n++;
    }
}

fn growth(edits: const Edit[:]) -> i64 {
    var size = 0;
    for op in edits { size += op.b-op.a-(op.end-op.start); }
    size
}

fn apply_text(d: LiveText&, t: const Transaction&) {
    if t.edits.len == 0 { return; }
    let size = d.size+t.offset;
    if max(d.size, size) < d.divide_at || t.edits.len > MANY_EDITS {
        let _ = whole_text(d);
        edit_front(d, t.edits, t.data, t.offset, d.start);
        d.size = size;
        return;
    }
    let near, end = divide_edits(d, t.edits);
    if near > 0 {
        let shift = growth(t.edits[..near]);
        let more = near < t.edits.len;
        let start = d.start-shift;
        if !more && shift != 0 && t.edits[near-1].end <= REACH && start >= 0 && start <= 2*HEAD_ROOM &&
           start+size <= d.limit {
            edit_front(d, t.edits, t.data, shift, start);
        } else {
            if more || (shift != 0 && d.front-end > 4*REACH) { cut_front(d, end); }
            clear_space(d, d.start+d.front+shift);
            edit_front(d, t.edits[..near], t.data, shift, d.start);
        }
    }
    if near < t.edits.len { edit_rest(d, t.edits[near..], t.data); }
    d.size = size;
    if d.rest.len > MAX_PIECES { let _ = whole_text(d); }
    else if d.spare.len > MAX_SPARE+2*d.packed { pack_spare(d); }
}

fn edit_front(d: LiveText&, edits: const Edit[:], data: const u8[:], shift: i64, start: i64) {
    let past = start+d.front+shift;
    let bytes .= slot_bytes(d.slot);
    if past > bytes.len { bytes.resize(past, 0); }
    move_gaps(bytes, d.start, start, d.front, edits, data);
    d.start = start;
    d.front += shift;
    if d.rest.len == 0 {
        bytes.resize(past, 0);
        d.spare.clear();
        d.packed = 0;
    }
}

// Short pieces that touch become one, so that typing at the same places
// again and again does not add any.
const SHORT = 1024;

fn add_bytes(d: LiveText&, pieces: Piece[>..]&, bytes: const u8[:]) {
    if bytes.len == 0 { return; }
    let at = d.spare.len;
    if pieces.len > 0 {
        let last .= pieces[pieces.len-1];
        if last.spare && last.from+last.len != at && last.len <= SHORT {
            d.spare.resize(at+last.len, 0);
            d.spare[at..].move_from(piece_bytes(d, last));
            last.from = at;
        }
        if last.spare && last.from+last.len == d.spare.len {
            d.spare.append(bytes);
            last.len += bytes.len;
            return;
        }
    }
    d.spare.append(bytes);
    pieces.push(Piece { from: at, len: bytes.len, left: 0, spare: true });
}

fn add_piece(d: LiveText&, pieces: Piece[>..]&, p: Piece) {
    if p.len == 0 { return; }
    if pieces.len > 0 {
        let last .= pieces[pieces.len-1];
        if last.spare == p.spare && last.from+last.len == p.from { last.len += p.len; return; }
        if last.spare && p.len <= SHORT {
            var bytes: u8[>..] = [];
            bytes.append(piece_bytes(d, p));
            add_bytes(d, pieces, bytes);
            return;
        }
    }
    pieces.push(p);
}

fn edit_rest(d: LiveText&, edits: const Edit[:], data: const u8[:]) {
    var fresh: Piece[>..] = [];
    // An edit at the end of the text can follow the front.
    var p = if d.rest.len > 0 { d.rest.pop() } else { Piece { from: 0, len: 0, left: 0 } };
    var at = d.size-p.left;
    for op in edits {
        while at+p.len < op.start {
            add_piece(d, fresh, p);
            at += p.len;
            p = d.rest.pop();
        }
        add_piece(d, fresh, first_part(p, op.start-at));
        add_bytes(d, fresh, data[op.a..op.b]);
        while at+p.len < op.end {
            at += p.len;
            p = d.rest.pop();
        }
        p = without(p, op.end-at);
        at = op.end;
    }
    add_piece(d, fresh, p);
    var left = if d.rest.len > 0 { d.rest[d.rest.len-1].left } else { 0 };
    while fresh.len > 0 {
        var q = fresh.pop();
        left += q.len;
        q.left = left;
        d.rest.push(q);
    }
}

// Drop the bytes that no piece has any more.
fn pack_spare(d: LiveText&) {
    var kept: u8[>..] = [];
    for &p in d.rest {
        if !p.spare { continue; }
        let at = kept.len;
        kept.append(piece_bytes(d, p));
        p.from = at;
    }
    d.spare.clear();
    d.spare.append(kept);
    d.packed = kept.len;
}

// The piece with the byte at POS. Edits and cursors go through the text in
// order, so it is often the one that was found last or the one behind that.
fn piece_at(d: LiveText&, pos: i64) -> i64 {
    let left = d.size-pos;
    for i in [d.found, d.found-1] {
        if i >= 0 && i < d.rest.len && d.rest[i].left >= left && (i == 0 || d.rest[i-1].left < left) {
            d.found = i;
            return i;
        }
    }
    var low = 0;
    var high = d.rest.len-1;
    while low < high {
        let mid = (low+high)/2;
        if d.rest[mid].left < left { low = mid+1; } else { high = mid; }
    }
    d.found = low;
    low
}

fn append_range(d: LiveText&, a: i64, b: i64, out: u8[>..]&) {
    if b <= d.front { out.append(front_text(d)[a..b]); return; }
    var at = a;
    if at < d.front { out.append(front_text(d)[at..]); at = d.front; }
    var i = piece_at(d, at);
    while at < b {
        let p = d.rest[i];
        let from = at-(d.size-p.left);
        let past = min(p.len, from+b-at);
        out.append(piece_bytes(d, p)[from..past]);
        at += past-from;
        i--;
    }
}

// The bytes from A to B, until the next call.
fn text_between(d: LiveText&, a: i64, b: i64) -> const u8[:] {
    if b <= d.front { return front_text(d)[a..b]; }
    d.lines.clear();
    append_range(d, a, b, d.lines);
    d.lines[..]
}

// The line of POS with a line on each side, and where it starts in the text.
// Not close to the end of the front this is all of the front. Valid until the
// next call.
fn lines_around(d: LiveText&, pos: i64) -> const u8[:], i64 {
    if pos+SHORT < d.front || d.rest.len == 0 { return front_text(d), 0; }
    var reach = 256;
    loop {
        let first = max(0, pos-reach);
        let past = min(d.size, pos+reach);
        let near = text_between(d, first, past);
        let a = if first == 0 { 0 } else { line_start(near, line_start(near, pos-first)-1) };
        let b = next_line(near, next_line(near, pos-first));
        if (a > 0 || first == 0) && (b < near.len || past == d.size) { return near[a..b], first+a; }
        reach *= 4;
    }
}

// The same for all of a range. What lies far away is the whole text.
fn text_around(d: LiveText&, r: Range) -> const u8[:], i64 {
    let text, base = lines_around(d, hi(r));
    if base == 0 || (lo(r) > base && text.len <= REACH) { return text, base; }
    return whole_text(d), 0;
}

fn aligned_range(d: LiveText&, r: Range) -> Range {
    let text, base = lines_around(d, hi(r));
    let at = hi(r)-base;
    let end = base+(if r.anchor == r.head { next_grapheme(text, at) } else { ceil_grapheme(text, at) });
    let start = if base == 0 || lo(r) > base { base+floor_grapheme(text, lo(r)-base) } else {
        let above, first = lines_around(d, lo(r));
        first+floor_grapheme(above, lo(r)-first)
    };
    var result = with_direction(range(start, end), r.head >= r.anchor);
    if result.anchor == r.anchor { result.old_col = r.old_col; result.old_row = r.old_row; }
    result
}

fn ensure_invariants(d: LiveText&, ranges: Range[>..]&, primary: i64&) {
    var last = 0;
    for r in ranges { last = max(last, hi(r)); }
    if ranges.len > MANY_EDITS { let _ = whole_text(d); }
    if last < d.front || d.rest.len == 0 { ensure_invariants(front_text(d), ranges, primary); return; }
    for &r in ranges {
        r.anchor = clamp(r.anchor, 0, d.size);
        r.head = clamp(r.head, 0, d.size);
        r = aligned_range(d, r);
    }
    normalize(ranges, primary);
}

// The line index with a complete text, wherever the front ends.
fn line_number(d: LiveText&, pos: i64, revision: i64) -> i64 {
    if pos < d.front || !lines_indexed(d.size, revision) { return line_number(text_through(d, pos), pos, revision); }
    let b = before_chunk(chunk_at_byte(min(pos, d.size)));
    b.rows+count_newlines(text_between(d, b.past, min(pos, d.size)))
}

fn line_pos(d: LiveText&, row: i64, revision: i64) -> i64 {
    if row <= 0 { return 0; }
    if !lines_indexed(d.size, revision) { return nth_newline(whole_text(d), row); }
    let i = chunk_at_row(row);
    if i == line_boundaries.len { return d.size; }
    let b = before_chunk(i);
    b.past+nth_newline(text_between(d, b.past, line_boundary(i).past), row-b.rows)
}

fn update_lines(d: LiveText&, t: const Transaction&, old_revision: i64, new_revision: i64) {
    let updated = update_chunks(d.size, t, old_revision, new_revision) { a, b =>
        count_newlines(text_between(d, a, b))
    };
    if !updated { index_lines(whole_text(d), new_revision); }
}
