// Incremental decoding for large JSON-RPC messages. Keep the original frame
// at the front of the transport until dispatch. Synchronous editor operations
// can then rewind this work and see exactly the same stream, including any
// messages beyond the current one. Small packets on other clients are free
// to run between turns of the large decoder.
namespace incoming;

import std;
import json;
import binary;
import stdx.byte_lanes;
import os;
import platform.linux;
import lsp.jsonrpc;

let THRESHOLD = 65536;
let QUANTUM = 32768;

enum Result { Pending, Ready, Invalid, Overflow }
enum Phase { Value, First, Key, Colon, Between, KeyText, StringText }

// Exact tokens sent back in a code action. Offset zero is outside the
// diagnostics array and represents a missing property.
struct DiagnosticFields {
    code: u32 = 0, code_end: u32 = 0,
    data: u32 = 0, data_end: u32 = 0,
}
enum Property { None, Code, Data }

struct Reader {
    ticket: i64 = 0,
    length: i64 = 0, loaded: i64 = 0, pos: i64 = 0,
    phase: Phase = Phase.Value, status: Result = Result.Pending,
    key: i64 = 0, key_end: i64 = 0,
    begin: i64 = 0, write_at: i64 = 0,
    limit: i64 = 0,
    field_depth: i64 = 0, provisional: bool = false,
    diagnostic_depth: i64 = 0, property: Property = Property.None,
    item_start: i64 = 0, ignored: i64 = 0,
    report: i64 = -1, report_start: i64 = 0, report_end: i64 = 0,
}

struct Container {
    object: bool, at: i64, last: i64 = -1, count: i64 = 0,
}

// A decoder owns every slice in its tree, including unescaped strings.
// The packet and a previously published diagnostic can be read side by
// side. Neither reader may borrow storage from a connection between turns.
root struct Decoder {
    state: Reader = Reader {},
    buffer: u8[>..] = [],
    scratch: u8[>..] = [],
    frames: Container[>..] = [],
    // Array-relative positions preserve the original wire representation.
    report_offsets: u32[>..] = [],
    fields: DiagnosticFields[>..] = [],
    // Only completions on this connection can defer option payloads.
    completions: i64[>..] = [],
}

var serial = 0;
var packet = Decoder {};
var prior = Decoder {};

// Each self-referencing tree needs a separate allocation root. Its
// strings always point into the corresponding decoder's byte buffer.
var nodes: json::Node[>..] = [];
var prior_nodes: json::Node[>..] = [];

fn values(d: const Decoder&) -> json::Node[>..]& {
    if d.state.ticket == 0 { return prior_nodes; }
    nodes
}

fn initialize(d: Decoder&, ticket: i64, length: i64, limit: i64) {
    d.state = Reader { ticket: ticket, length: length, limit: limit, .. };
    d.completions.clear();
    d.report_offsets.clear();
    d.fields.clear();
    d.frames.clear();
    if ticket == 0 { prior_nodes.clear(); } else { nodes.clear(); }
}

fn claim(length: i64) -> i64 {
    if packet.state.ticket != 0 { return 0; }
    serial++;
    initialize(packet, serial, length, unix::document_limit() / 64);
    serial
}

fn expect_completion(id: i64) { if id > 0 { packet.completions.push(id); } }

fn completion_response(d: Decoder&) -> bool {
    let id = rpc::integer(values(d)[0], "id");
    for pending in d.completions { if id == pending { return true; } }
    false
}

fn release(ticket: i64) {
    if packet.state.ticket == ticket { packet.state.ticket = 0; }
}

fn node(at: i64) -> json::Node? {
    if at < 0 || at >= nodes.len { return null; }
    nodes[at]
}

// A consumer can resume by index without retaining a reference across
// polls. The reader arena is reused only after every consumer has finished.
fn member(parent: i64, name: const u8[:]) -> i64 {
    if parent < 0 || parent >= nodes.len { return -1; }
    let item .= json::member(nodes[parent], name);
    guard item else { return -1; }
    nodes.index_of(item)
}

fn first(parent: i64) -> i64 {
    if parent < 0 || parent >= nodes.len || nodes[parent].first == null { return -1; }
    parent + 1
}

fn following(at: i64) -> i64 {
    let next .= nodes[at].next;
    guard next else { return -1; }
    nodes.index_of(next)
}

// cache_option needs just the fields used for display and sorting.
// Container index -1 suppresses allocation for an omitted subtree.
// Tokenization, syntax checks, escape validation and deadlines are
// identical for both retained and deferred values.
fn option_field(key: const u8[:]) -> bool {
    key == "label" || key == "filterText" || key == "sortText" || key == "kind" ||
    key == "preselect" || key == "deprecated" || key == "tags" || key == "documentation"
}

fn append_value(d: Decoder&, value: json::Value) {
    if d.state.ticket == 0 { append_node(d, prior_nodes, value); }
    else { append_node(d, nodes, value); }
}

fn append_node(d: Decoder&, tree: json::Node[>..]&, value: json::Value) {
    let reader .= d.state;
    let index = tree.len;
    let key = d.buffer[reader.key..reader.key_end];
    reader.key = 0;
    reader.key_end = 0;
    reader.phase = Phase.Between;
    if reader.field_depth > 0 {
        // A selected item is parsed on its own. Preserve the node bound
        // for every individual item, including all its deferred fields.
        if index - reader.item_start + reader.ignored >= reader.limit {
            reader.status = Result.Overflow;
            return;
        }
        let parent = d.frames[d.frames.len - 1];
        if parent.at < 0 || (d.frames.len == reader.field_depth && parent.object && !option_field(key)) {
            reader.ignored++;
            return;
        }
    }
    if index >= reader.limit { reader.status = Result.Overflow; return; }
    let child .= tree.push(json::Node { next: null, first: null, key: key, val: value });
    if d.frames.len > 0 {
        let parent .= d.frames[d.frames.len - 1];
        if parent.last < 0 { tree[parent.at].first .= child; }
        else { tree[parent.last].next .= child; }
        parent.count++;
        parent.last = index;
    }
}

fn close_container(d: Decoder&) {
    let tree .= values(d);
    let reader .= d.state;
    let parent = d.frames[d.frames.len - 1];
    if parent.at >= 0 {
        if parent.at == reader.report {
            reader.report_end = reader.pos + 1;
            reader.field_depth = 0;
            reader.diagnostic_depth = 0;
        }
        tree[parent.at].val = if parent.object { json::Value.Obj { count: parent.count } }
                               else { json::Value.Arr { count: parent.count } };
    }
    d.frames.pop_n(1);
    reader.phase = Phase.Between;
    reader.pos++;
}

fn open_string(d: Decoder&, key: bool) {
    let reader .= d.state;
    reader.phase = if key { Phase.KeyText } else { Phase.StringText };
    reader.pos++;
    reader.begin = reader.pos;
    reader.write_at = reader.pos;
}

// Scan each string once, pausing between complete escapes. A UTF-16
// pair must stay together even if its high surrogate ends at the boundary.
fn string_part(d: Decoder&) -> bool {
    let reader .= d.state;
    let at = reader.pos;
    let bound = min(at + QUANTUM, reader.length);
    var escaped = false;
    var next = at;
    var closed = false;
    while next < bound {
        if next + 8 <= bound {
            let word = binary::u64le(d.buffer, next);
            let special = lanes::control(word) | lanes::zero(word ^ 0x2222222222222222) |
                          lanes::zero(word ^ 0x5c5c5c5c5c5c5c5c);
            if special == 0 { next += 8; continue; }
            next += ctz(special) / 8;
        }
        let c = d.buffer[next];
        if c < 32 { return false; }
        if c == '"' { closed = true; break; }
        if c != '\\' { next++; continue; }
        escaped = true;
        if next + 1 >= reader.length { return false; }
        if d.buffer[next + 1] != 'u' { next += 2; continue; }
        if next + 6 > reader.length { return false; }
        let a = ascii::hex_value(d.buffer[next + 2]);
        let b = ascii::hex_value(d.buffer[next + 3]);
        next += 6;
        if a == 13 && b >= 8 && b < 12 && next + 6 <= reader.length &&
           d.buffer[next] == '\\' && d.buffer[next + 1] == 'u' &&
           ascii::hex_value(d.buffer[next + 2]) == 13 && ascii::hex_value(d.buffer[next + 3]) >= 12 {
            next += 6;
        }
    }
    if !closed && bound == reader.length { return false; }
    if escaped {
        d.scratch.clear();
        let s, ok = json::decode_string(d.buffer, at, next, d.scratch);
        if !ok { return false; }
        d.buffer[reader.write_at..reader.write_at + s.len].copy_from(s);
        reader.write_at += s.len;
    } else {
        let b = reader.write_at + next - at;
        if reader.write_at != at { d.buffer[reader.write_at..b].move_from(d.buffer[at..next]); }
        reader.write_at = b;
    }
    reader.pos = next;
    if !closed { return true; }
    reader.pos++;
    if reader.phase == Phase.KeyText {
        reader.key = reader.begin;
        reader.key_end = reader.write_at;
        reader.phase = Phase.Colon;
    } else {
        append_value(d, json::Value.Str { s: d.buffer[reader.begin..reader.write_at] });
    }
    true
}

fn literal(d: Decoder&, word: const u8[:], value: json::Value) -> bool {
    let reader .= d.state;
    let end = reader.pos + word.len;
    if end > reader.length || d.buffer[reader.pos..end] != word { return false; }
    reader.pos = end;
    append_value(d, value);
    true
}

fn array_item(payload: const u8[:], ordinal: i64) -> const u8[:] {
    let a = packet.state.report_start + packet.report_offsets[ordinal];
    let last = ordinal + 1 == packet.report_offsets.len;
    var b = if last { packet.state.report_end - 1 }
            else { packet.state.report_start + packet.report_offsets[ordinal + 1] };
    while a < b && json::is_space(payload[b - 1]) { b--; }
    if !last {
        b--;
        while a < b && json::is_space(payload[b - 1]) { b--; }
    }
    payload[a..b]
}

fn value_token(d: Decoder&, c: u8, raw: const u8[:]) -> bool {
    let tree .= values(d);
    let reader .= d.state;
    if reader.report >= 0 && d.frames.len > 0 && d.frames[d.frames.len - 1].at == reader.report {
        d.report_offsets.push((reader.pos - reader.report_start) as u32);
        if reader.diagnostic_depth > 0 { d.fields.push(DiagnosticFields {}); }
        reader.item_start = tree.len;
        reader.ignored = 0;
    } else if reader.diagnostic_depth > 0 && reader.diagnostic_depth == d.frames.len &&
              d.frames[d.frames.len - 1].object {
        let fields .= d.fields[d.fields.len - 1];
        let key = d.buffer[reader.key..reader.key_end];
        if key == "data" && fields.data == 0 {
            fields.data = reader.pos as u32;
            reader.property = Property.Data;
        } else if key == "code" && fields.code == 0 {
            fields.code = reader.pos as u32;
            reader.property = Property.Code;
        }
    }
    if c == '"' { open_string(d, false); return string_part(d); }
    if c == '{' || c == '[' {
        let index = tree.len;
        // Make an earlier id available through json::member while the
        // root envelope is still being parsed.
        append_value(d, if c == '{' { json::Value.Obj { count: 0 } } else { json::Value.Null });
        if reader.status == Result.Overflow { return true; }
        // Both CompletionItem[] and CompletionList.items are valid wire
        // shapes. Pull diagnostics use the latter and push notifications
        // use params.diagnostics.
        if reader.ticket > 0 && c == '[' && d.frames.len <= 2 && reader.report < 0 {
            let outer = if d.frames.len == 2 { tree[d.frames[1].at].key } else { "" };
            let name = tree[index].key;
            if (outer == "params" && name == "diagnostics") || (outer == "result" && name == "items") ||
               (d.frames.len == 1 && name == "result") {
                reader.report = index;
                reader.report_start = reader.pos;
                if d.completions.len > 0 && name != "diagnostics" {
                    // JSON objects are unordered. If the ID comes after
                    // result, validate our assumption at the end of the
                    // frame and replay unprojected on a mismatch.
                    reader.provisional = member(0, "id") < 0;
                    if reader.provisional || completion_response(d) { reader.field_depth = d.frames.len + 2; }
                }
                if reader.field_depth == 0 && name != "result" { reader.diagnostic_depth = d.frames.len + 2; }
            }
        }
        let stored = if tree.len == index { -1 } else { index };
        d.frames.push(Container { object: c == '{', at: stored, .. });
        reader.phase = Phase.First;
        reader.pos++;
        return true;
    }
    if c == 't' { return literal(d, "true", json::Value.Bool { v: true }); }
    if c == 'f' { return literal(d, "false", json::Value.Bool { v: false }); }
    if c == 'n' { return literal(d, "null", json::Value.Null); }
    let n = json::scan_number(raw, reader.pos);
    if n.end <= reader.pos { return false; }
    reader.pos = n.end;
    if n.is_int { append_value(d, json::Value.Int { v: n.int }); }
    else { append_value(d, json::Value.Num { v: n.value }); }
    true
}

fn token(d: Decoder&, raw: const u8[:]) -> bool {
    let reader .= d.state;
    if reader.phase == Phase.KeyText || reader.phase == Phase.StringText { return string_part(d); }
    let at = reader.pos;
    // The entire value, including any nested containers, ends before
    // whitespace or the next separator at the item's own depth.
    if reader.property != Property.None && reader.phase == Phase.Between &&
       reader.diagnostic_depth == d.frames.len {
        let fields .= d.fields[d.fields.len - 1];
        if reader.property == Property.Data { fields.data_end = at as u32; }
        else { fields.code_end = at as u32; }
        reader.property = Property.None;
    }
    if json::is_space(d.buffer[at]) {
        reader.pos = json::skip_space(d.buffer[..min(at + QUANTUM, reader.length)], at);
        return true;
    }
    let c = d.buffer[at];
    if reader.phase == Phase.First || reader.phase == Phase.Between {
        if d.frames.len == 0 { return false; }
        let object = d.frames[d.frames.len - 1].object;
        if c == (if object { '}' } else { ']' }) {
            close_container(d);
            return true;
        }
        let after = reader.phase == Phase.Between;
        reader.phase = if object { Phase.Key } else { Phase.Value };
        if after {
            if c != ',' { return false; }
            reader.pos++;
            return true;
        }
    }
    if reader.phase == Phase.Key {
        if c != '"' { return false; }
        open_string(d, true);
        return string_part(d);
    }
    if reader.phase == Phase.Colon {
        if c != ':' { return false; }
        reader.pos++;
        reader.phase = Phase.Value;
        return true;
    }
    value_token(d, c, raw)
}

// A positive ticket describes a complete JSON-RPC envelope. A reader
// with ticket zero stops after one value in a previously validated array.
// A full token step covers at most QUANTUM bytes before its final string
// chunk, which may extend another QUANTUM plus a complete surrogate pair.
// Numbers can be longer and are scanned directly in the immutable input.
fn decode(d: Decoder&, bytes: const u8[:], deadline_ns: i64) -> Result {
    let reader .= d.state;
    if bytes.len != reader.length { return Result.Invalid; }
    let single = reader.ticket == 0;
    while reader.status == Result.Pending {
        let at = reader.loaded;
        let needed = if single { min(reader.length, reader.pos + 2 * QUANTUM + 12) } else { reader.length };
        if at < needed {
            let end = min(reader.length, at + QUANTUM);
            let overwrite = min(end, d.buffer.len);
            if overwrite > at { d.buffer[at..overwrite].copy_from(bytes[at..overwrite]); }
            if overwrite < end { d.buffer.append(bytes[overwrite..end]); }
            reader.loaded = end;
        } else {
            let limit = reader.pos + QUANTUM;
            for _ in 256 {
                if reader.pos >= reader.length {
                    if reader.phase != Phase.Between || d.frames.len > 0 { reader.status = Result.Invalid; }
                    else if reader.provisional && !completion_response(d) {
                        initialize(d, reader.ticket, reader.length, reader.limit);
                    } else { reader.status = Result.Ready; }
                    break;
                }
                if !token(d, bytes) { reader.status = Result.Invalid; break; }
                if reader.status != Result.Pending { break; }
                if single && reader.phase == Phase.Between && d.frames.len == 0 {
                    reader.status = Result.Ready;
                    break;
                }
                if reader.pos >= limit { break; }
            }
        }
        if reader.status == Result.Pending && deadline_ns >= 0 && clock_ns() >= deadline_ns { break; }
    }
    reader.status
}

fn step(bytes: const u8[:], deadline_ns: i64) -> Result {
    if packet.state.ticket == 0 { return Result.Invalid; }
    decode(packet, bytes, deadline_ns)
}

// The original array is already validated. Start at its next element,
// reusing prefetched bytes after the last decoded value. String unescaping
// only writes within that value. Keep the window small on ordinary reports
// and allow it to grow when a single element needs more room.
fn begin_item(base: i64, pos: i64, length: i64) -> i64 {
    let offset = pos - base;
    let loaded = prior.state.loaded;
    let reuse = base >= 0 && offset >= prior.state.pos && offset < loaded && offset < 2 * QUANTUM;
    let first = if reuse { base } else { pos };
    initialize(prior, 0, length - first, unix::document_limit() / 64);
    if reuse {
        prior.state.pos = offset;
        prior.state.loaded = loaded;
    }
    first
}
