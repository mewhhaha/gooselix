// helix-stdx/src/protocol.rs. The LSP and DAP transports share the same
// bounded Content-Length framing and accept startup log lines.
namespace rpc;

import std;

let MAX_HEADER_BYTES = 8 * 1024;
let MAX_MESSAGE_BYTES = 64 * 1024 * 1024;

fn header_name(actual: const u8[:], lower: const u8[:]) -> bool {
    if actual.len != lower.len { return false; }
    for c, i in actual {
        if (if c >= 'A' && c <= 'Z' { c + 32 } else { c }) != lower[i] { return false; }
    }
    true
}

fn length_header(bytes: const u8[:]) -> i64 {
    let text = trim(bytes);
    if text.len == 0 { return -1; }
    var length = 0;
    for c in text {
        if !ascii::is_digit(c) { return -1; }
        length = length * 10 + (c - '0');
        if length > MAX_MESSAGE_BYTES { return -1; }
    }
    length
}

// Return (body offset, body length). A negative offset is a terminal framing
// error, zero indicates more bytes are needed. Never allocate from the header.
fn read_frame(bytes: const u8[:], eof: bool = false, limit: i64 = MAX_MESSAGE_BYTES) -> i64, i64 {
    var p = 0;
    var saw = false;
    var length = -1;
    for i in min(bytes.len, MAX_HEADER_BYTES) {
        if bytes[i] != '\n' { continue; }
        let line = bytes[p..i];
        p = i + 1;
        if line.len == 0 || line == "\r" {
            if !saw { continue; }
            if length < 0 { return -1, 0; }
            if bytes.len - p < length {
                if eof { return -1, 0; }
                return 0, 0;
            }
            return p, length;
        }
        let name, content, found = split_once(trim(line), ':');
        if !found { continue; }
        if header_name(name, "content-length") {
            if length >= 0 { return -1, 0; }
            length = length_header(content);
            if length < 0 || length > limit { return -1, 0; }
            saw = true;
        } else if header_name(name, "content-type") { saw = true; }
    }
    if bytes.len > MAX_HEADER_BYTES || (eof && bytes.len != 0) { return -1, 0; }
    return 0, 0;
}

// A frame full of numbers can fit as bytes but overflow the JSON node
// array. Count the first value in each nonempty container and subsequent
// elements, skipping quoted content. Syntax checking remains in json::parse.
fn fits_nodes(body: const u8[:], limit: i64) -> bool {
    if body.len <= limit { return true; }
    var quoted = false;
    var escaped = false;
    var first = false;
    var count = 1;
    for c in body {
        if quoted {
            if escaped { escaped = false; }
            else if c == '\\' { escaped = true; }
            else if c == '"' { quoted = false; }
            continue;
        }
        if c == ' ' || c == '\n' || c == '\r' || c == '\t' { continue; }
        if first && c != ']' && c != '}' { count++; }
        first = c == '[' || c == '{';
        if c == '"' { quoted = true; }
        if c == ',' { count++; }
        if count > limit { return false; }
    }
    count <= limit
}

fn frame(out: u8[>..]&, body: const u8[:]) {
    format(out, "Content-Length: ", body.len, "\r\n\r\n", body);
}
