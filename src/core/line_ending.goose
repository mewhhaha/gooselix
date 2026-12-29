// Port of helix-core/src/line_ending.rs with Helix's default LF/CRLF mode.
// Indices in all text APIs are UTF-8 byte gaps. Line and column numbers are
// zero based. A trailing newline gives the document an empty last line.
namespace hx;

import std;

fn str_is_line_ending(s: const u8[:]) -> bool {
    s == "\n" || s == "\r\n"
}

fn get_line_ending(line: const u8[:]) -> const u8[:] {
    if line.len == 0 || line[line.len - 1] != '\n' { return ""; }
    if line.len >= 2 && line[line.len - 2] == '\r' { return "\r\n"; }
    return "\n";
}

fn auto_detect_line_ending(text: const u8[:]) -> const u8[:] {
    for ch, i in text {
        if ch == '\n' {
            if i > 0 && text[i - 1] == '\r' { return "\r\n"; }
            return "\n";
        }
    }
    return "\n";
}

fn line_start(text: const u8[:], pos: i64) -> i64 {
    var p = clamp(pos, 0, text.len);
    while p > 0 && text[p - 1] != '\n' { p -= 1; }
    return p;
}

// First gap after the line containing pos, clamped to EOF.
fn next_line(text: const u8[:], pos: i64) -> i64 {
    var p = clamp(pos, 0, text.len);
    while p < text.len {
        p += 1;
        if text[p - 1] == '\n' { break; }
    }
    return p;
}

fn prev_line(text: const u8[:], pos: i64) -> i64 {
    line_start(text, line_start(text, pos) - 1)
}

// The gap before the line ending, or EOF for an unterminated line.
fn line_end(text: const u8[:], pos: i64) -> i64 {
    var p = clamp(pos, 0, text.len);
    while p < text.len && text[p] != '\n' { p += 1; }
    if p < text.len && p > 0 && text[p - 1] == '\r' { return p - 1; }
    return p;
}

fn line_number(text: const u8[:], pos: i64) -> i64 {
    var n = 0;
    for byte in text[..clamp(pos, 0, text.len)] {
        if byte == '\n' { n += 1; }
    }
    return n;
}

fn line_count(text: const u8[:]) -> i64 { line_number(text, text.len) + 1 }

fn line_pos(text: const u8[:], row: i64) -> i64 {
    if row <= 0 { return 0; }
    var n = 0;
    for byte, i in text {
        if byte == '\n' {
            n += 1;
            if n == row { return i + 1; }
        }
    }
    return text.len;
}

fn line_without_line_ending(text: const u8[:], row: i64) -> const u8[:] {
    let a = line_pos(text, row);
    return text[a..line_end(text, a)];
}

fn end_without_line_ending(text: const u8[:]) -> i64 {
    text.len - get_line_ending(text).len
}
