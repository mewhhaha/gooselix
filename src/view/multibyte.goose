// WHATWG legacy multibyte encodings used by helix-view/src/document.rs.
// See src/view/LICENSE-encoding_rs. Strict conversions fail on invalid
// sequences. Document reads use the decoder's U+FFFD replacement mode.
namespace encoding;
import std;
import platform.linux;
import core.chars;
import stdx.bundle;
import view.codec_indexes;
import view.transcode;

// Dense decoder arrays use a 16-bit scalar, or 24 bits for Big5.
// Sorted encoder records contain a scalar and two wire bytes. The first
// index_char reads them.
var multibyte: u8[>..] = [];

fn codec(name: const u8[:]) -> i64 {
    if name == "Big5" { return BIG5; }
    if name == "EUC-KR" { return EUC_KR; }
    if name == "GBK" || name == "gb18030" { return GB18030; }
    if name == "EUC-JP" { return JIS0208; }
    if name == "Shift_JIS" { return SHIFT_JIS; }
    if name == "ISO-2022-JP" { return ISO_2022_JP; }
    return -1;
}

fn index_char(offset: i64, width: i64) -> i64 {
    if multibyte.len == 0 { let _ = bundle::read("src/view/whatwg.bin", multibyte); }
    let a: i64 = multibyte[offset];
    let b: i64 = multibyte[offset+1];
    let c: i64 = if width == 3 { multibyte[offset+2] } else { 0 };
    return a+(b<<8)+(c<<16);
}

fn mapped_scalar(id: i64, pointer: i64, out: u8[>..]&) -> bool {
    let table = CODECS[id];
    if pointer < 0 || pointer >= table.size { return false; }
    let ch = index_char(table.forward+pointer*table.width, table.width);
    if ch != 0 { push_utf8(out, ch); return true; }
    if id == BIG5 && (pointer == 1133 || pointer == 1135 || pointer == 1164 || pointer == 1166) {
        push_utf8(out, if pointer < 1164 { 0xca } else { 0xea });
        push_utf8(out, if pointer == 1133 || pointer == 1164 { 0x304 } else { 0x30c });
        return true;
    }
    return false;
}

fn pair_index(id: i64, ch: i64) -> i64 {
    let table = CODECS[id];
    var lo = 0;
    var hi = table.count;
    while lo < hi {
        let mid = (lo+hi)/2;
        let offset = table.reverse+mid*(table.width+2);
        let value = index_char(offset, table.width);
        if value == ch { return offset+table.width; }
        if value < ch { lo = mid+1; } else { hi = mid; }
    }
    return -1;
}

fn write_pair(out: u8[>..]&, at: i64) {
    out.push(multibyte[at]);
    out.push(multibyte[at+1]);
}

// The GB18030 range index advances both columns by one between rows.
// The private-use mapping for pointer 7457 replaces a single code point.
fn range_map(value: i64, source: const u16[:], target: const u16[:]) -> i64 {
    var lo = 0;
    var hi = source.len;
    while lo+1 < hi {
        let mid = (lo+hi)/2;
        if source[mid] <= value { lo = mid; } else { hi = mid; }
    }
    return value-source[lo]+target[lo];
}

fn gb18030_decode(pointer: i64) -> i64 {
    if pointer == 7457 { return 0xe7c7; }
    if pointer <= 39419 { return range_map(pointer, GB18030_RANGE_POINTERS, GB18030_RANGE_OFFSETS); }
    if pointer >= 189000 && pointer <= 1237575 { return pointer-189000+0x10000; }
    return -1;
}

fn gb18030_encode(ch: i64, out: u8[>..]&) {
    var pointer = ch-0x10000+189000;
    if ch == 0xe7c7 { pointer = 7457; }
    else if ch < 0x10000 { pointer = range_map(ch, GB18030_RANGE_OFFSETS, GB18030_RANGE_POINTERS); }
    out.push((pointer/12600+0x81) as u8);
    out.push((pointer/1260%10+0x30) as u8);
    out.push((pointer/10%126+0x81) as u8);
    out.push((pointer%10+0x30) as u8);
}

fn pair_pointer(id: i64, a: i64, b: i64) -> i64 {
    if a < 0x81 || a > 0xfe { return -1; }
    if id == BIG5 {
        if b >= 0x40 && b <= 0x7e { return (a-0x81)*157+b-0x40; }
        if b >= 0xa1 && b <= 0xfe { return (a-0x81)*157+b-0x62; }
    } else if id == EUC_KR {
        if b >= 0x41 && b <= 0xfe { return (a-0x81)*190+b-0x41; }
    } else if id == JIS0208 || id == JIS0212 {
        if a >= 0xa1 && b >= 0xa1 && b <= 0xfe { return (a-0xa1)*94+b-0xa1; }
    } else if id == GB18030 || id == SHIFT_JIS {
        if b < 0x40 || b == 0x7f || b > 0xfe { return -1; }
        let trail = b-(if b < 0x7f { 0x40 } else { 0x41 });
        if id == GB18030 { return (a-0x81)*190+trail; }
        if (a > 0x9f && a < 0xe0) || a > 0xfc || b > 0xfc { return -1; }
        return (a-(if a < 0xa0 { 0x81 } else { 0xc1 }))*188+trail;
    }
    return -1;
}

const ASCII_SET = 0;
const ROMAN = 1;
const KATAKANA = 2;
const KANJI = 3;

// ISO-2022-JP keeps the active set on malformed escapes. Reconsume
// everything following the ESC in that set, including another ESC.
fn decode_iso2022(src: const u8[:], out: u8[>..]&, replace: bool) -> bool {
    let limit = unix::document_limit();
    var state = ASCII_SET;
    var escaped = false;
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        let b: i64 = src[p];
        p += 1;
        if b == 27 {
            let seq = src[p..min(p+2, src.len)];
            if seq == "(B" { state = ASCII_SET; }
            else if seq == "(J" { state = ROMAN; }
            else if seq == "(I" { state = KATAKANA; }
            else if seq == "$@" || seq == "$B" { state = KANJI; }
            else {
                if !replace { return false; }
                push_utf8(out, 0xfffd);
                escaped = false;
                continue;
            }
            if escaped {
                if !replace { return false; }
                push_utf8(out, 0xfffd);
            }
            escaped = true;
            p += 2;
            continue;
        }
        escaped = false;
        if state == KANJI {
            if b >= 0x21 && b <= 0x7e && p < src.len && src[p] != 27 {
                let trail: i64 = src[p];
                p += 1;
                if trail >= 0x21 && trail <= 0x7e &&
                   mapped_scalar(JIS0208, (b-0x21)*94+trail-0x21, out) { continue; }
            }
        } else if state == KATAKANA {
            if b >= 0x21 && b <= 0x5f { push_utf8(out, b-0x21+0xff61); continue; }
        } else if b < 128 && b != 14 && b != 15 {
            if state == ROMAN && b == 0x5c { push_utf8(out, 0xa5); }
            else if state == ROMAN && b == 0x7e { push_utf8(out, 0x203e); }
            else { out.push(b as u8); }
            continue;
        }
        if !replace { return false; }
        push_utf8(out, 0xfffd);
    }
    return out.len <= limit;
}

// Advance across exactly one non-ASCII sequence. A malformed trail
// below 0x80 must be decoded again so an ASCII delimiter is never lost.
fn consume_sequence(src: const u8[:], id: i64, p: i64&, out: u8[>..]&) -> bool {
    var a: i64 = src[p];
    p += 1;
    if id == SHIFT_JIS {
        if a == 0x80 { push_utf8(out, a); return true; }
        if a >= 0xa1 && a <= 0xdf { push_utf8(out, a-0xa1+0xff61); return true; }
        if a == 0xa0 || a > 0xfc { return false; }
    }
    if id == GB18030 && a == 0x80 { push_utf8(out, 0x20ac); return true; }
    if p == src.len || a < 0x81 || a > 0xfe { return false; }
    if id == JIS0208 && a < 0xa1 && a != 0x8e && a != 0x8f { return false; }
    var b: i64 = src[p];
    var index = id;
    if id == JIS0208 && a == 0x8e {
        if b >= 128 { p += 1; }
        if b < 0xa1 || b > 0xdf { return false; }
        push_utf8(out, b-0xa1+0xff61);
        return true;
    }
    if id == JIS0208 && a == 0x8f {
        if b >= 128 { p += 1; }
        if b < 0xa1 || b > 0xfe || p == src.len { return false; }
        index = JIS0212;
        a = b;
        b = src[p];
    }
    if id == GB18030 && b >= '0' && b <= '9' {
        // An incomplete prefix at EOF is one error. On a bad third or
        // fourth byte GB18030 reconsumes the digit and subsequent bytes.
        if p+1 == src.len { p += 1; return false; }
        let c: i64 = src[p+1];
        if c < 0x81 || c > 0xfe { return false; }
        if p+2 == src.len { p += 2; return false; }
        let d: i64 = src[p+2];
        if d < '0' || d > '9' { return false; }
        p += 3;
        let ch = gb18030_decode((((a-0x81)*10+b-48)*126+c-0x81)*10+d-48);
        if ch < 0 { return false; }
        push_utf8(out, ch);
        return true;
    }
    let valid = mapped_scalar(index, pair_pointer(index, a, b), out);
    if valid || b >= 128 { p += 1; }
    return valid;
}

fn decode_multibyte(src: const u8[:], name: const u8[:], out: u8[>..]&, replace: bool = false) -> bool {
    let limit = unix::document_limit();
    let id = codec(name);
    if id < 0 { return false; }
    if id == ISO_2022_JP { return decode_iso2022(src, out, replace); }
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        if src[p] < 128 { out.push(src[p]); p += 1; continue; }
        if !consume_sequence(src, id, p, out) {
            if !replace { return false; }
            push_utf8(out, 0xfffd);
        }
    }
    return out.len <= limit;
}

fn iso_state(state: i64&, target: i64, out: u8[>..]&) {
    if state == target { return; }
    if target == ASCII_SET { out.append("\x1b(B"); }
    else if target == ROMAN { out.append("\x1b(J"); }
    else { out.append("\x1b$B"); }
    state = target;
}

// Shift Out, Shift In and Escape cannot occur as literal input in
// ISO-2022-JP. encoding_rs reports U+FFFD for these three failures.
fn iso_control(ch: i64) -> bool { ch == 14 || ch == 15 || ch == 27 }

fn encode_multibyte(src: const u8[:], name: const u8[:], out: u8[>..]&, document: bool, unmapped: i64&) -> bool {
    let limit = unix::document_limit();
    let id = codec(name);
    if id < 0 { return false; }
    var state = ASCII_SET;
    var p = 0;
    while p < src.len {
        if out.len > limit { return false; }
        let ch, q = hx::decode_char(src, p);
        if src[p] >= 128 && q == p+1 { return false; }
        p = q;
        if ch < 128 {
            if id == ISO_2022_JP {
                if state != ROMAN || ch == 0x5c || ch == 0x7e { iso_state(state, ASCII_SET, out); }
                if iso_control(ch) {
                    if !document { unmapped = 0xfffd; return false; }
                    numeric_reference(out, 0xfffd);
                    continue;
                }
            }
            out.push(ch as u8);
            continue;
        }
        if id == GB18030 {
            if ch == 0x20ac && name == "GBK" { out.push(0x80); continue; }
            let at = pair_index(id, ch);
            if ch != 0xe5e5 && at >= 0 { write_pair(out, at); }
            else if ch != 0xe5e5 && name != "GBK" { gb18030_encode(ch, out); }
            else if document { numeric_reference(out, ch); }
            else { unmapped = ch; return false; }
            continue;
        }
        if id == JIS0208 || id == SHIFT_JIS || id == ISO_2022_JP {
            if ch == 0xa5 || ch == 0x203e {
                if id == ISO_2022_JP { iso_state(state, ROMAN, out); }
                out.push(if ch == 0xa5 { 0x5c } else { 0x7e });
                continue;
            }
            if id != ISO_2022_JP && ch >= 0xff61 && ch <= 0xff9f {
                if id == JIS0208 { out.push(0x8e); }
                out.push((ch-0xff61+0xa1) as u8);
                continue;
            }
            if ch == 0x80 && id == SHIFT_JIS { out.push(0x80); continue; }
            if ch == 0x2212 {
                if id == SHIFT_JIS { out.append("\x81\x7c"); }
                else if id == JIS0208 { out.append("\xa1\xdd"); }
                else { iso_state(state, KANJI, out); out.append("\x21\x5d"); }
                continue;
            }
        }
        let at = pair_index(id, ch);
        if at >= 0 {
            if id == ISO_2022_JP { iso_state(state, KANJI, out); }
            write_pair(out, at);
        } else if document {
            // Numeric references are safe in both Roman and ASCII states.
            if state == KANJI { iso_state(state, ASCII_SET, out); }
            numeric_reference(out, ch);
        } else { unmapped = ch; return false; }
    }
    // Helix passes an empty final chunk to Encoder::encode_from_utf8,
    // which returns before encoding_rs can emit a trailing escape.
    if !document && state != ASCII_SET { iso_state(state, ASCII_SET, out); }
    return out.len <= limit;
}
