// Workspace regex searches report complete lines. A multiline expression
// can merge adjacent hits, preserving both the first and last preview row.
namespace hgrep;
import std;
import binary;
import os;
import core.chars;
import core.utf16;
import core.line_ending;
import core.search.compiler;
import core.search.matcher;
import core.search.program;

// grep-searcher sniffs a UTF-16 BOM before testing for NUL bytes.
// A chunk boundary can split a code unit or a surrogate pair.
enum Input { Unknown, Utf8, Utf16LE, Utf16BE }
const BLOCK = 65536;
// encoding_rs_io's 8 KiB transcode buffer holds 4,096 UTF-16 units.
const UTF16_BLOCK = 4096;
struct Decoder {
    encoding: Input = Input.Unknown,
    odd: i64 = -1,
    lead: i64 = -1,
    units: i64 = 0,
    checked: i64 = 0,
    // grep-searcher line buffer, with offsets relative to the retained
    // input. ready is the exclusive end of the last published line.
    started: bool = false,
    ready: i64 = 0,
    origin: i64 = 0,
    last: i64 = 0,
    searched: i64 = 0,
    capacity: i64 = BLOCK,
    invalid: bool = false,
    done: bool = false,
}

// LineBuffer::clear retains the allocation for the next file assigned
// to this search worker. It affects binary detection after long lines.
fn restart(d: Decoder&) {
    let capacity = d.capacity;
    d = Decoder { capacity: capacity, .. };
}

fn valid_match(text: const u8[:]) -> bool {
    const HIGH: u64 = 0x8080808080808080;
    const LOW: u64 = 0x7f7f7f7f7f7f7f7f;
    var p = 0;
    while p < text.len {
        // For ASCII lanes 0x7f + byte sets the high bit exactly for
        // nonzero bytes, with no carry between adjacent lanes.
        if p+8 <= text.len {
            let word = binary::u64le(text, p);
            if (word & HIGH) == 0 && ((word+LOW)&HIGH) == HIGH { p += 8; continue; }
        }
        if text[p] == 0 { return false; }
        if text[p] < 128 { p += 1; continue; }
        let q = hx::next_char(text, p);
        if q <= p+1 { return false; }
        p = q;
    }
    return true;
}

// Model the searcher's own read boundaries, independent of the physical
// chunks supplied to feed. Its UTF-8 BOM peeker returns the first three
// unmarked bytes in a separate read. Later reads publish complete lines,
// retaining any partial line and growing only when it fills the buffer.
fn publish_lines(d: Decoder&, text: const u8[:], limit: i64) {
    if !d.started {
        if d.encoding == Input.Utf8 {
            if limit < 3 { return; }
            d.ready = if starts_with(text, "\xef\xbb\xbf") { 3 } else { hx::line_start(text, 3) };
            d.last = d.ready;
            d.searched = 3;
        }
        d.started = true;
    }
    while d.searched < limit {
        let boundary = d.ready+d.capacity;
        let end = min(limit, boundary);
        let last = hx::line_start(text[d.searched..end], end-d.searched);
        if last > 0 { d.last = d.searched+last; }
        d.searched = end;
        if end == boundary {
            if d.last > d.ready { d.ready = d.last; }
            else { d.capacity *= 3; }
        }
    }
}

// Return the byte limit imposed by a NUL in this block, or -1 to continue.
fn binary_end(d: Decoder&, text: const u8[:], from: i64, multiple: bool) -> i64 {
    let relative = find(text[from..], "\0");
    if multiple {
        if relative < 0 { return -1; }
        let bom = if starts_with(text, "\xef\xbb\xbf") { 3 } else { 0 };
        if from+relative < bom+BLOCK { return 0; }
        d.invalid = true;
        return -1;
    }
    if relative < 0 {
        if d.encoding == Input.Utf8 && (d.started || text.len >= BLOCK) { publish_lines(d, text, text.len); }
        return -1;
    }
    // A binary block ends the search. Earlier complete blocks still
    // produce results, including those already drained by the picker.
    publish_lines(d, text, from+relative);
    return d.ready;
}

fn check_binary(d: Decoder&, text: u8[>..]&, from: i64, multiple: bool) -> bool {
    let end = binary_end(d, text, from, multiple);
    if end < 0 { return true; }
    if end == 0 { return false; }
    text.pop_n(text.len-end);
    if !d.invalid && d.checked < d.ready { d.invalid = !valid_match(text[d.checked..]); }
    d.done = true;
    return true;
}

fn feed(d: Decoder&, data: const u8[:], out: u8[>..]&, multiple: bool, final: bool) -> bool {
    var pos = 0;
    var start = out.len;
    if d.encoding == Input.Unknown {
        start = 0;
        while pos < data.len && out.len < 2 { out.push(data[pos]); pos += 1; }
        if out.len < 2 && !final { return true; }
        if out == "\xff\xfe" { d.encoding = Input.Utf16LE; out.clear(); }
        else if out == "\xfe\xff" { d.encoding = Input.Utf16BE; out.clear(); }
        else { d.encoding = Input.Utf8; }
    }
    if d.encoding == Input.Utf8 { out.append(data[pos..]); }
    else {
        for byte in data[pos..] {
            if d.odd < 0 { d.odd = byte; continue; }
            let unit = if d.encoding == Input.Utf16LE { d.odd + (byte as i64)*256 } else { d.odd*256 + byte };
            d.odd = -1;
            let _ = hx::utf16_unit(d.lead, unit, out);
            if !multiple {
                d.units += 1;
                if d.units == UTF16_BLOCK {
                    if !check_binary(d, out, start, false) { return false; }
                    if d.done { return true; }
                    publish_lines(d, out, out.len);
                    d.ready = d.last;
                    d.units = 0;
                    start = out.len;
                }
            }
        }
        if final && (d.lead >= 0 || d.odd >= 0) { push_utf8(out, 0xfffd); }
    }
    if !check_binary(d, out, start, multiple) { return false; }
    if d.done { return true; }
    if d.encoding == Input.Utf8 && !d.invalid {
        var end = out.len;
        if !final && end > d.checked {
            end -= 1;
            while end > d.checked && (out[end]&192) == 128 && end+4 > out.len { end -= 1; }
        }
        if !valid_match(out[d.checked..end]) { d.invalid = true; }
        d.checked = end;
    }
    d.done = final;
    return true;
}

struct Scan {
    it: hxre::Iter = hxre::Iter {},
    offset: i64 = 0,
    // Regex progress and line resolution can each span several frames.
    hit: hxre::Hit = hxre::Hit {},
    first: i64 = -1,
    tail: i64 = 0,
    head: i64 = -1,
    verify: i64 = -1,
    pos: i64 = 0,
    row: i64 = 0,
    last_row: i64 = -1,
    invalid: bool = false,
    validated: i64 = 0,
    stopped: bool = false,
    rejected: bool = false,
    strip_bom: bool = true,
    pending: Rows = Rows {},
}

struct Rows { first: i64 = -1, last: i64 = -1, extend: bool = false }

fn found(rows: Rows) -> bool { rows.first >= 0 }
fn paused(rows: Rows) -> bool { rows.first == hxre::PAUSED }

fn compile(p: hxre::Program&, pattern: const u8[:], smart_case: bool) -> bool {
    var err: u8[>..] = [];
    // grep-regex builds an alternation of noncapturing groups. The
    // closing delimiter matters when extended syntax ends in a comment.
    var wrapped: u8[>..] = [];
    format(wrapped, "(?:", pattern, ")");
    return hxre::compile(p, wrapped, smart_case, false, err, true);
}

fn multiline(p: const hxre::Program&) -> bool {
    for op in p.ops {
        // grep-regex reserves newline for both text and line anchors.
        if op.kind == hxre::Kind.Look && op.value <= hxre::END_LINE { return true; }
        if hxre::consumes(p, op, '\n') { return true; }
    }
    return false;
}

// A short regex can match near the start of a multi-megabyte line. Keep
// its postprocessing on the same budget as matching and file reads.
fn count_to(s: Scan&, text: const u8[:], to: i64, deadline_ns: i64) -> bool {
    while s.pos < to {
        let end = if deadline_ns > 0 { min(s.pos+BLOCK, to) } else { to };
        s.row += hx::count_newlines(text[s.pos..], end-s.pos);
        s.pos = end;
        if end < to && clock_ns() >= deadline_ns { return false; }
    }
    return true;
}

// Consume one batch after next_rows is exhausted. An incomplete final
// line and split UTF-8 sequence stay in the buffer for the next read.
fn drain(d: Decoder&, text: u8[>..]&, s: Scan&, deadline_ns: i64) -> bool {
    let n = d.ready;
    if !count_to(s, text, n, deadline_ns) { return false; }
    let rest = text.len-n;
    if rest > 0 { text[..rest].move_from(text[n..]); }
    text.pop_n(n);
    d.checked = max(0, d.checked-n);
    d.last -= n;
    d.searched -= n;
    d.ready = 0;
    s = Scan { row: s.row, invalid: d.invalid, strip_bom: false, .. };
    return true;
}

fn finish_line(s: Scan&, text: const u8[:], deadline_ns: i64) -> bool {
    while s.tail < text.len {
        let end = if deadline_ns > 0 { min(s.tail+BLOCK, text.len) } else { text.len };
        s.tail += hx::nth_newline(text[s.tail..end], 1);
        if s.tail == text.len || text[s.tail-1] == '\n' { return true; }
        if clock_ns() >= deadline_ns { return false; }
    }
    return true;
}

// The UTF-8 sink checks complete matched lines. If the file contains
// invalid bytes elsewhere, search both ways to find those boundaries.
// A validation chunk must never split a valid UTF-8 scalar.
fn verify_lines(s: Scan&, text: const u8[:], deadline_ns: i64) -> bool, bool {
    while s.verify < 0 {
        let begin = max(s.validated, s.head-BLOCK);
        s.head = begin+hx::line_start(text[begin..s.head], s.head-begin);
        if s.head == s.validated || text[s.head-1] == '\n' { s.verify = s.head; }
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return false, false; }
    }
    while s.verify < s.tail {
        var end = min(s.verify+BLOCK, s.tail);
        if end < s.tail {
            while end+4 > s.verify+BLOCK && (text[end]&192) == 128 { end -= 1; }
        }
        if !valid_match(text[s.verify..end]) { return true, false; }
        s.verify = end;
        if end < s.tail && deadline_ns > 0 && clock_ns() >= deadline_ns { return false, false; }
    }
    s.validated = s.tail;
    return true, true;
}

// A pending hit leaves the matcher and line counters intact. The caller
// can cancel by discarding this cursor, or resume with a new deadline.
fn find_rows(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
             s: Scan&, multiple: bool, deadline_ns: i64) -> Rows {
    let pending = Rows { first: hxre::PAUSED, .. };
    if !s.hit.found() {
        if s.strip_bom && s.offset == 0 && starts_with(text, "\xef\xbb\xbf") { s.offset = 3; }
        if s.offset >= text.len { return Rows {}; }
        var hit = hxre::resume_match(p, m, text[s.offset..], s.it, deadline_ns);
        if !hit.found() { return Rows { first: hit.start, .. }; }
        hit.start += s.offset;
        hit.end += s.offset;
        if multiple {
            // grep-searcher calls find on the remaining byte slice. This is
            // observable for anchored and empty matches on adjacent lines.
            s.offset = hit.end;
            if hit.start == hit.end { s.offset += 1; }
            s.it = hxre::Iter {};
        }
        if hit.start == text.len && text[text.len-1] == '\n' { return Rows {}; }
        s.hit = hit;
        s.first = -1;
        s.tail = max(hit.start, hit.end-1);
        s.head = -1;
        s.verify = -1;
    }
    if s.first < 0 {
        if !count_to(s, text, s.hit.start, deadline_ns) { return pending; }
        s.first = s.row;
    }
    let final_byte = max(s.hit.start, s.hit.end-1);
    if multiple && !count_to(s, text, final_byte, deadline_ns) { return pending; }
    let check = s.invalid && s.validated <= final_byte;
    if (!multiple || check) && s.head < 0 {
        if !finish_line(s, text, deadline_ns) { return pending; }
        s.head = max(s.hit.start, s.validated);
    }
    let extend = s.last_row >= 0 && s.first <= s.last_row+(if multiple { 1 } else { 0 });
    if check {
        let ready, valid = verify_lines(s, text, deadline_ns);
        if !ready { return pending; }
        if !valid { return Rows { first: -3, extend: extend, .. }; }
    }
    s.hit.start = -1;
    s.last_row = max(s.last_row, s.row);
    if !multiple {
        // A single-line regex consumes no LF. Skip the rest of the line
        // once, keeping the matcher and row counter at the same boundary.
        s.it.at = max(s.it.at, s.tail-s.offset);
        s.pos = s.tail;
        if s.tail == text.len { s.it.at += 1; }
        if s.tail > 0 && text[s.tail-1] == '\n' { s.row += 1; }
    }
    return Rows { first: s.first, last: s.last_row, extend: extend };
}

// The UTF8 sink checks matched lines only. If some input bytes are not
// UTF-8, retain the last group until it can no longer be extended by an
// adjacent invalid line. Other valid lines still yield normal results.
fn next_rows(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
             s: Scan&, multiple: bool, deadline_ns: i64) -> Rows {
    if !s.invalid { return find_rows(p, m, text, s, multiple, deadline_ns); }
    if s.stopped { return Rows {}; }
    loop {
        let rows = find_rows(p, m, text, s, multiple, deadline_ns);
        if rows.paused() { return rows; }
        if !rows.found() {
            s.stopped = true;
            s.rejected = rows.first == -3;
            if s.rejected && rows.extend { return Rows {}; }
            return s.pending;
        }
        if rows.extend { s.pending.last = rows.last; }
        else {
            let previous = s.pending;
            s.pending = rows;
            if previous.first >= 0 { return previous; }
        }
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return Rows { first: hxre::PAUSED, .. }; }
    }
}

// true requests another read. A suspended matcher always keeps its
// input, including a cut in the middle of a decoded physical read.
fn scan_block(p: const hxre::Program&, m: hxre::Machine&, d: Decoder&, text: u8[>..]&,
              s: Scan&, multiple: bool, deadline_ns: i64) -> Rows, bool {
    if !d.done && d.ready == 0 { return Rows {}, true; }
    let end = if d.done { text.len } else { d.ready };
    s.invalid = d.invalid;
    let rows = next_rows(p, m, text[..end], s, multiple, deadline_ns);
    if rows.first != -1 || d.done || s.rejected { return rows, false; }
    if !drain(d, text, s, deadline_ns) { return Rows { first: hxre::PAUSED, .. }, false; }
    return Rows {}, true;
}

// Open documents are already UTF-8. Borrow the current revision for each
// call and keep only offsets across frames. The same binary boundaries
// and matcher apply as for a file read in blocks.
fn view_rows(p: const hxre::Program&, m: hxre::Machine&, d: Decoder&, text: const u8[:],
             s: Scan&, multiple: bool, deadline_ns: i64) -> Rows {
    d.encoding = Input.Utf8;
    loop {
        if d.done || d.ready > d.origin {
            let bytes = text[d.origin..d.ready];
            s.invalid = d.invalid;
            let rows = next_rows(p, m, bytes, s, multiple, deadline_ns);
            if rows.first != -1 || d.done || s.rejected { return rows; }
            if !count_to(s, bytes, bytes.len, deadline_ns) { return Rows { first: hxre::PAUSED, .. }; }
            d.origin = d.ready;
            s = Scan { row: s.row, strip_bom: false, .. };
        }
        let end = min(text.len, d.checked+BLOCK);
        let limit = binary_end(d, text[..end], d.checked, multiple);
        d.checked = end;
        if limit >= 0 || end == text.len {
            d.done = true;
            d.ready = if limit >= 0 { limit } else { end };
        }
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return Rows { first: hxre::PAUSED, .. }; }
    }
    return Rows {};
}
