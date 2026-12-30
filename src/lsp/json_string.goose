// JSON strings used by the language-server transport. The same byte
// mask locates string delimiters on input and bytes to escape on output.
namespace rpc;

import std;
import binary;
import stdx.byte_lanes;

inline fn escape_mask(word: u64) -> u64 {
    lanes::control(word) | lanes::zero(word ^ 0x2222222222222222) |
    lanes::zero(word ^ 0x5c5c5c5c5c5c5c5c)
}

inline fn short_control(c: u8) -> bool {
    c == '\n' || c == '\r' || c == '\t' || c == 8 || c == 12
}

// Each escape adds one byte, except a Unicode control escape adds five.
fn escaped_len(text: const u8[:]) -> i64 {
    var size = text.len;
    var at = 0;
    while at + 8 <= text.len {
        let word = binary::u64le(text, at);
        let mask = escape_mask(word);
        if mask != 0 {
            size += popcount(mask);
            // Ignoring bits 0 and 2 matches BS, TAB, FF and CR (8, 9,
            // 12 and 13). LF (10) is the fifth short control escape.
            let common = lanes::zero((word & 0xfafafafafafafafa) ^ 0x0808080808080808) |
                         lanes::zero(word ^ 0x0a0a0a0a0a0a0a0a);
            size += 4 * popcount(lanes::control(word) & ~common);
        }
        at += 8;
    }
    for c in text[at..] {
        if c < 32 { size += if short_control(c) { 1 } else { 5 }; }
        else if c == '"' || c == '\\' { size++; }
    }
    size
}

inline fn escape_one(out: u8[>..]&, c: u8) {
    out.push('\\');
    if c == '"' || c == '\\' { out.push(c); }
    else if c == '\n' { out.push('n'); }
    else if c == '\r' { out.push('r'); }
    else if c == '\t' { out.push('t'); }
    else if c == 8 { out.push('b'); }
    else if c == 12 { out.push('f'); }
    else {
        out.append("u00");
        out.push("0123456789abcdef"[c >> 4]);
        out.push("0123456789abcdef"[c & 15]);
    }
}

// A multibyte scalar may cross chunks because only ASCII bytes escape.
fn write_escaped(out: u8[>..]&, text: const u8[:]) {
    var first = 0;
    var at = 0;
    while at + 8 <= text.len {
        var mask = escape_mask(binary::u64le(text, at));
        while mask != 0 {
            let p = at + ctz(mask) / 8;
            if p > first { out.append(text[first..p]); }
            escape_one(out, text[p]);
            first = p + 1;
            mask &= mask - 1;
        }
        at += 8;
    }
    while at < text.len {
        let c = text[at];
        if c < 32 || c == '"' || c == '\\' {
            if at > first { out.append(text[first..at]); }
            escape_one(out, c);
            first = at + 1;
        }
        at++;
    }
    if first < at { out.append(text[first..at]); }
}

fn write_string(out: u8[>..]&, text: const u8[:]) {
    out.push('"');
    write_escaped(out, text);
    out.push('"');
}
