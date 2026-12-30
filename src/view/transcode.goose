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
        let cmp = compare(key,LABELS[mid].name);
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
        push_utf8(out,if ch == 0 { 0xfffd } else { ch });
    }
    return out.len <= limit;
}

fn numeric_reference(out: u8[>..]&, ch: i64) {
    format(out,"&#",ch,";");
}

fn encode_single(src: const u8[:], index: i64, out: u8[>..]&, document: bool, unmapped: i64&) -> bool {
    let limit = unix::document_limit();
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        if src[p] < 128 { out.push(src[p]); p += 1; continue; }
        let ch,q = hx::decode_char(src,p);
        var i = 0;
        while i < 128 && INDEXES[index][i] != ch { i += 1; }
        if i < 128 { out.push((128+i) as u8); }
        else if document && q > p+1 { numeric_reference(out,ch); }
        else { unmapped = ch; return false; }
        p = q;
    }
    return out.len <= limit;
}

fn unicode_units(name: const u8[:]) -> i64 {
    if name == "utf-16le" || name == "UTF-16LE" { return 2; }
    if name == "utf-16be" || name == "UTF-16BE" { return -2; }
    if name == "utf-32le" || name == "UTF-32LE" { return 4; }
    if name == "utf-32be" || name == "UTF-32BE" { return -4; }
    return 0;
}

fn decode_units(src: const u8[:], units: i64, out: u8[>..]&, replace: bool = false) -> bool {
    let limit = unix::document_limit();
    let n = abs(units);
    if src.len%n != 0 && !replace { return false; }
    var p = 0;
    var lead = -1;
    while p+n <= src.len {
        if out.len > limit { return false; }
        var ch = 0;
        for i in n {
            let at = if units > 0 { p+n-1-i } else { p+i };
            ch = (ch << 8) | src[at];
        }
        if n == 2 {
            if !hx::utf16_unit(lead,ch,out) && !replace { return false; }
        } else {
            if ch > 0x10ffff || (ch >= 0xd800 && ch <= 0xdfff) {
                if !replace { return false; }
                ch = 0xfffd;
            }
            push_utf8(out,ch);
        }
        p += n;
    }
    // A final high surrogate and any following odd byte form one
    // incomplete sequence, even when the last unit is truncated.
    if lead >= 0 || p < src.len {
        if !replace { return false; }
        push_utf8(out,0xfffd);
    }
    return out.len <= limit;
}

fn emit_unit(out: u8[>..]&, units: i64, value: i64) {
    let n = abs(units);
    for i in n {
        let offset = if units > 0 { i } else { n-1-i };
        out.push(((value >> (offset*8)) & 255) as u8);
    }
}

fn encode_units(src: const u8[:], units: i64, out: u8[>..]&) -> bool {
    let limit = unix::document_limit();
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        let ch,q = hx::decode_char(src,p);
        if src[p] >= 128 && q == p+1 { return false; }
        if abs(units) == 2 && ch >= 0x10000 {
            emit_unit(out,units,0xd800 + ((ch-0x10000) >> 10));
            emit_unit(out,units,0xdc00 + (ch&1023));
        } else { emit_unit(out,units,ch); }
        p = q;
    }
    return out.len <= limit;
}
