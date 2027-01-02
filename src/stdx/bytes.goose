// Comparisons and searches that read eight bytes at a time. Those of the
// standard library go byte by byte, which shows in whole documents, in the
// cells of a screen and in the paths of a large repository.
namespace bytes;
import std;
import binary;
import stdx.byte_lanes;

// The number of equal bytes at the start of two texts.
fn equal_prefix(a: const u8[:], b: const u8[:]) -> i64 {
    let n = min(a.len, b.len);
    var at = 0;
    while at+32 <= n {
        let different = (binary::u64le(a, at) ^ binary::u64le(b, at)) |
                        (binary::u64le(a, at+8) ^ binary::u64le(b, at+8)) |
                        (binary::u64le(a, at+16) ^ binary::u64le(b, at+16)) |
                        (binary::u64le(a, at+24) ^ binary::u64le(b, at+24));
        if different != 0 { break; }
        at += 32;
    }
    while at+8 <= n {
        let different = binary::u64le(a, at) ^ binary::u64le(b, at);
        if different != 0 { return at+ctz(different)/8; }
        at += 8;
    }
    while at < n && a[at] == b[at] { at++; }
    at
}

fn same(a: const u8[:], b: const u8[:]) -> bool {
    a.len == b.len && (a.len == 0 || a[0] .== b[0] || equal_prefix(a, b) == a.len)
}

// Negative if A comes first, and zero if the two are equal.
fn compare(a: const u8[:], b: const u8[:]) -> i64 {
    let at = equal_prefix(a, b);
    if at == a.len || at == b.len { return a.len-b.len; }
    a[at]-(b[at] as i64)
}

// The white space of ASCII without the vertical tab, as in HTML, CSS and Rust.
fn blank(c: u8) -> bool { c == ' ' || c == '\t' || c == '\n' || c == 12 || c == '\r' }

// The first position of a byte from START on, or the end of the text.
fn next(text: const u8[:], start: i64, byte: u8) -> i64 {
    let wanted = (byte as u64)*0x0101010101010101;
    var at = start;
    while at+8 <= text.len {
        let hits = lanes::zero(binary::u64le(text, at) ^ wanted);
        if hits != 0 { return at+ctz(hits)/8; }
        at += 8;
    }
    while at < text.len && text[at] != byte { at++; }
    at
}
