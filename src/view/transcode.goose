// helix-view/src/document.rs::Encoder, and the WHATWG single-byte codecs.
// Save uses encoding_rs numeric character references for unrepresentable
// scalars. Strict conversions (including :character-info) report failure.
namespace encoding;
import std;
import platform.linux;
import core.chars;
import core.utf16;
import view.encoding_labels;

fn label_space(b: u8) -> bool {
    b == '\t' || b == '\n' || b == 12 || b == '\r' || b == ' '
}

fn for_label(input: const u8[:]) -> const u8[:] {
    var a = 0;
    var b = input.len;
    while a < b && label_space(input[a]) { a += 1; }
    while b > a && label_space(input[b-1]) { b -= 1; }
    if a == b || b-a > 64 { return ""; }
    var key: u8[..64] = [];
    key.append(input[a..b]);
    to_lower(key);
    var lo = 0;
    var hi = LABELS.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let cmp = compare(key, LABELS[mid].name);
        if cmp == 0 { return LABELS[mid].canonical; }
        if cmp < 0 { hi = mid; } else { lo = mid+1; }
    }
    return "";
}

fn decode_single(src: const u8[:], index: i64, out: u8[>..]&, replace: bool = false) -> bool {
    let limit = unix::document_limit();
    for b in src {
        if out.len > limit { return false; }
        if b < 128 { out.push(b); continue; }
        let ch = INDEXES[index][b-128];
        if ch == 0 && !replace { return false; }
        push_utf8(out, if ch == 0 { 0xfffd } else { ch });
    }
    return out.len <= limit;
}

fn numeric_reference(out: u8[>..]&, ch: i64) {
    format(out, "&#", ch, ";");
}

fn encode_single(src: const u8[:], index: i64, out: u8[>..]&, document: bool, unmapped: i64&) -> bool {
    let limit = unix::document_limit();
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        if src[p] < 128 { out.push(src[p]); p += 1; continue; }
        let ch, q = hx::decode_char(src, p);
        var i = 0;
        while i < 128 && INDEXES[index][i] != ch { i += 1; }
        if i < 128 { out.push((128+i) as u8); }
        else if document && q > p+1 { numeric_reference(out, ch); }
        else { unmapped = ch; return false; }
        p = q;
    }
    return out.len <= limit;
}

// The sign of the byte order of UTF-16, or zero for other encodings.
fn utf16_order(name: const u8[:]) -> i64 {
    if name == "utf-16le" || name == "UTF-16LE" { return 1; }
    if name == "utf-16be" || name == "UTF-16BE" { return -1; }
    return 0;
}

fn decode_utf16(src: const u8[:], little: bool, out: u8[>..]&, replace: bool = false) -> bool {
    let limit = unix::document_limit();
    if src.len%2 != 0 && !replace { return false; }
    let low = if little { 0 } else { 1 };
    var p = 0;
    var lead = -1;
    while p+2 <= src.len {
        if out.len > limit { return false; }
        let unit = (src[p+1-low] as i64 << 8) | src[p+low];
        if !hx::utf16_unit(lead, unit, out) && !replace { return false; }
        p += 2;
    }
    // A final high surrogate and any following odd byte form one
    // incomplete sequence, even when the last unit is truncated.
    if lead >= 0 || p < src.len {
        if !replace { return false; }
        push_utf8(out, 0xfffd);
    }
    return out.len <= limit;
}

fn push_unit(out: u8[>..]&, little: bool, unit: i64) {
    out.push((if little { unit & 255 } else { unit >> 8 }) as u8);
    out.push((if little { unit >> 8 } else { unit & 255 }) as u8);
}

fn encode_utf16(src: const u8[:], little: bool, out: u8[>..]&) -> bool {
    let limit = unix::document_limit();
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        let ch, q = hx::decode_char(src, p);
        if src[p] >= 128 && q == p+1 { return false; }
        if ch >= 0x10000 {
            push_unit(out, little, 0xd800 + ((ch-0x10000) >> 10));
            push_unit(out, little, 0xdc00 + (ch&1023));
        } else { push_unit(out, little, ch); }
        p = q;
    }
    return out.len <= limit;
}
