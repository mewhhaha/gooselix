// Workspace regex searches report complete lines. A multiline expression
// can merge adjacent hits, preserving both the first and last preview row.
namespace hgrep;
import std;
import os;
import core.chars;
import core.line_ending;
import core.search.compiler;
import core.search.matcher;
import core.search.program;

// grep-searcher sniffs a UTF-16 BOM before testing for NUL bytes.
// A chunk boundary can split a code unit or a surrogate pair.
struct Decoder {
    endian: i64 = 0,
    odd: i64 = -1,
    lead: i64 = -1,
    checked: i64 = 0,
    invalid: bool = false,
    done: bool = false,
}

fn utf16_unit(d: Decoder&, unit: i64, out: u8[>..]&) {
    if d.lead >= 0 {
        let high = d.lead;
        d.lead = -1;
        if unit >= 0xdc00 && unit <= 0xdfff {
            push_utf8(out,0x10000 + (high-0xd800)*1024 + unit-0xdc00);
            return;
        }
        push_utf8(out,0xfffd);
    }
    if unit >= 0xd800 && unit <= 0xdbff { d.lead = unit; }
    else if unit >= 0xdc00 && unit <= 0xdfff { push_utf8(out,0xfffd); }
    else { push_utf8(out,unit); }
}

fn valid_match(text: const u8[:]) -> bool {
    var p = 0;
    while p < text.len {
        if text[p] == 0 { return false; }
        if text[p] < 128 { p += 1; continue; }
        let q = hx::next_char(text,p);
        if q <= p+1 { return false; }
        p = q;
    }
    return true;
}

const BLOCK = 65536;

// The line buffer publishes complete lines after every read. The BOM
// sniffer returns the first three unmarked bytes in a separate read,
// even if they already contain a newline. A later NUL keeps those rows.
fn check_binary(d: Decoder&, text: u8[>..]&, from: i64, multiple: bool) -> bool {
    let relative = find(text[from..],"\0");
    if relative < 0 { return true; }
    let nul = from+relative;
    let bom = starts_with(text,"\xef\xbb\xbf");
    var end = if bom { 3 } else { 0 };
    if multiple {
        if nul < end+BLOCK { return false; }
        d.invalid = true;
        return true;
    }
    if d.endian == 2 && !bom && nul >= 3 { end = hx::line_start(text,3); }
    var capacity = BLOCK;
    while end+capacity <= nul {
        let next = hx::line_start(text,end+capacity);
        if next <= end { capacity *= 3; }
        else { end = next; }
    }
    if end == 0 { return false; }
    text.pop_n(text.len-end);
    d.invalid = !valid_match(text);
    d.done = true;
    return true;
}

fn feed(d: Decoder&, data: const u8[:], out: u8[>..]&, multiple: bool, final: bool) -> bool {
    var pos = 0;
    var start = out.len;
    if d.endian == 0 {
        start = 0;
        while pos < data.len && out.len < 2 { out.push(data[pos]); pos += 1; }
        if out.len < 2 && !final { return true; }
        if out == "\xff\xfe" { d.endian = 1; out.clear(); }
        else if out == "\xfe\xff" { d.endian = -1; out.clear(); }
        else { d.endian = 2; }
    }
    if d.endian == 2 { out.append(data[pos..]); }
    else {
        for byte in data[pos..] {
            if d.odd < 0 { d.odd = byte; continue; }
            let unit = if d.endian == 1 { d.odd + (byte as i64)*256 } else { d.odd*256 + byte };
            d.odd = -1;
            utf16_unit(d,unit,out);
        }
        if final && (d.lead >= 0 || d.odd >= 0) { push_utf8(out,0xfffd); }
    }
    if !check_binary(d,out,start,multiple) { return false; }
    if d.done { return true; }
    if d.endian == 2 && !d.invalid {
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
    pos: i64 = 0,
    row: i64 = 0,
    last_row: i64 = -1,
    invalid: bool = false,
    validated: i64 = 0,
    stopped: bool = false,
    pending: Rows = Rows {},
}

struct Rows { first: i64 = -1, last: i64 = -1, extend: bool = false }

fn compile(p: hxre::Program&, pattern: const u8[:], smart_case: bool) -> bool {
    var err: u8[>..] = [];
    // grep-regex builds an alternation of noncapturing groups. The
    // closing delimiter matters when extended syntax ends in a comment.
    var wrapped: u8[>..] = [];
    format(wrapped,"(?:",pattern,")");
    return hxre::compile(p,wrapped,smart_case,false,err,true);
}

fn multiline(p: const hxre::Program&) -> bool {
    for op in p.ops {
        // grep-regex reserves newline for both text and line anchors.
        if op.kind == hxre::Kind.Look && op.value <= hxre::END_LINE { return true; }
        if hxre::consumes(p,op,'\n') { return true; }
    }
    return false;
}

// A pending hit leaves the matcher and line counters intact. The caller
// can cancel by discarding this cursor, or resume with a new deadline.
fn find_rows(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
             s: Scan&, multiple: bool, deadline_ns: i64) -> Rows {
    if s.offset == 0 && starts_with(text,"\xef\xbb\xbf") { s.offset = 3; }
    if s.offset >= text.len { return Rows {}; }
    var hit = hxre::resume_match(p,m,text[s.offset..],s.it,deadline_ns);
    if hit.start < 0 { return Rows { first:hit.start, .. }; }
    hit.start += s.offset;
    hit.end += s.offset;
    if multiple {
        // grep-searcher calls find on the remaining byte slice. This is
        // observable for anchored and empty matches on adjacent lines.
        s.offset = hit.end;
        if hit.start == hit.end { s.offset += 1; }
        s.it = hxre::Iter {};
    }
    if hit.start == text.len && (text.len == 0 || text[text.len-1] == '\n') { return Rows {}; }
    s.row += hx::count_newlines(text[s.pos..],hit.start-s.pos);
    s.pos = hit.start;
    let extent = if hit.end > hit.start { hit.end-1-hit.start } else { 0 };
    let last = s.row+hx::count_newlines(text[hit.start..],extent);
    if !multiple {
        s.it.at = max(s.it.at,hit.start-s.offset+hx::nth_newline(text[hit.start..],1));
        if s.it.at+s.offset == text.len { s.it.at += 1; }
    }
    let extend = s.last_row >= 0 && s.row <= s.last_row+(if multiple { 1 } else { 0 });
    if s.invalid && s.validated <= hit.start+extent {
        let begin = if hit.start < s.validated { s.validated } else { hx::line_start(text,hit.start) };
        s.validated = hx::next_line(text,hit.start+extent);
        if !valid_match(text[begin..s.validated]) { return Rows { first:-3,extend:extend, .. }; }
    }
    s.last_row = max(s.last_row,last);
    return Rows { first:s.row,last:s.last_row,extend:extend };
}

// The UTF8 sink checks matched lines only. If some input bytes are not
// UTF-8, retain the last group until it can no longer be extended by an
// adjacent invalid line. Other valid lines still yield normal results.
fn next_rows(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
             s: Scan&, multiple: bool, deadline_ns: i64) -> Rows {
    if !s.invalid { return find_rows(p,m,text,s,multiple,deadline_ns); }
    if s.stopped { return Rows {}; }
    while true {
        let rows = find_rows(p,m,text,s,multiple,deadline_ns);
        if rows.first == -2 { return rows; }
        if rows.first < 0 {
            s.stopped = true;
            if rows.first == -3 && rows.extend { return Rows {}; }
            return s.pending;
        }
        if rows.extend { s.pending.last = rows.last; }
        else {
            let previous = s.pending;
            s.pending = rows;
            if previous.first >= 0 { return previous; }
        }
        if deadline_ns > 0 && clock_ns() >= deadline_ns { return Rows { first:-2, .. }; }
    }
}
