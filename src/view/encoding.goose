// helix-view/src/document.rs -- on-disk encodings. The editor always
// addresses UTF-8 bytes. Transcode at the boundary, before opening a file
// for writing, so failed conversions cannot truncate a user's document.
namespace encoding;
import std;
import platform.linux;
import core.chars;
import view.encoding_labels;
import view.transcode;
import view.multibyte;
import view.detect_encoding;

fn valid_utf8(text: const u8[:]) -> bool { hx::valid_utf8(text) }

// One display row per path, even for names containing line breaks or
// columns. A placeholder stands for each control character. It has no
// width in a table cell, but still counts toward the length of a match.
// The caller retains the original byte string for file access.
// Return whether the display label differs from the original path.
fn path_label(src: const u8[:], out: u8[>..]&) -> bool {
    let start = out.len;
    for b in src {
        if b < 32 || b >= 127 {
            append_lossy(src,out);
            for &ch in out[start..] {
                if ch < 32 || ch == 127 { ch = 1; }
            }
            return out[start..] != src;
        }
    }
    out.append(src);
    false
}

// Size of the invalid unit starting at p, and whether it ended at EOF
// while still a possible prefix of a valid scalar. The boundary check on
// the second byte excludes overlong sequences, surrogates and > U+10FFFF.
fn invalid_unit(src: const u8[:], p: i64) -> i64, bool {
    let b = src[p];
    if b < 194 || b > 244 { return 1,false; }
    var end = p+1;
    if b >= 224 && end < src.len {
        let lo = if b == 224 { 160 } else if b == 240 { 144 } else { 128 };
        let hi = if b == 237 { 159 } else if b == 244 { 143 } else { 191 };
        if src[end] >= lo && src[end] <= hi {
            end += 1;
            if b >= 240 && end < src.len && (src[end]&192) == 128 { end += 1; }
        }
    }
    return end-p,end == src.len;
}

// core::str::Utf8Error for the first malformed sequence.
fn utf8_error(text: const u8[:], out: u8[>..]&) {
    let at = hx::valid_bytes(text);
    let size,incomplete = invalid_unit(text,at);
    if incomplete { format(out,"incomplete utf-8 byte sequence from index ",at); }
    else { format(out,"invalid utf-8 sequence of ",size," bytes from index ",at); }
}

// String::from_utf8_lossy replaces each maximal incomplete prefix with
// one U+FFFD. Never allow malformed subprocess bytes into document ranges
// or JSON responses. Preserve contiguous valid spans without re-encoding.
fn append_lossy(src: const u8[:], out: u8[>..]&) {
    let _ = append_lossy_checked(src,out);
}

fn append_lossy_checked(src: const u8[:], out: u8[>..]&) -> bool {
    let limit = unix::document_limit();
    var p = 0;
    var start = 0;
    while p < src.len {
        let b = src[p];
        if b < 128 { p += 1; continue; }
        let _,q = hx::decode_char(src,p);
        if q > p+1 { p = q; continue; }
        if p-start+3 > limit-out.len { return false; }
        out.append(src[start..p]);
        push_utf8(out,0xfffd);
        let size,_ = invalid_unit(src,p);
        p += size;
        start = p;
    }
    if src.len-start > limit-out.len { return false; }
    out.append(src[start..]);
    return true;
}

fn utf8(name: const u8[:]) -> bool {
    name == "utf-8" || name == "utf8" || name == "UTF-8" || name == "UTF8"
}

fn decode_text(src: const u8[:], name: const u8[:], out: u8[>..]&, replace: bool) -> bool {
    if utf8(name) {
        if replace { return append_lossy_checked(src,out); }
        if src.len > unix::document_limit()-out.len || !valid_utf8(src) { return false; }
        out.append(src);
        return true;
    }
    let units = unicode_units(name);
    if units != 0 { return decode_units(src,units,out,replace); }
    let index = single_byte_index(name);
    if index >= 0 { return decode_single(src,index,out,replace); }
    if name == "replacement" {
        if src.len > 0 { push_utf8(out,0xfffd); }
        return true;
    }
    return decode_multibyte(src,name,out,replace);
}

fn convert(src: const u8[:], from: const u8[:], to: const u8[:], out: u8[>..]&) -> bool {
    if utf8(to) { return decode_text(src,from,out,false); }
    return utf8(from) && from_utf8(src,to,out,false);
}

fn from_utf8(src: const u8[:], to: const u8[:], out: u8[>..]&, document: bool) -> bool {
    var ignored = -1;
    return encode_checked(src,to,out,document,ignored);
}

// Preserve EncoderResult::Unmappable for strict callers that display the
// offending scalar. Capacity errors have no associated character.
fn encode_checked(src: const u8[:], to: const u8[:], out: u8[>..]&, document: bool, unmapped: i64&) -> bool {
    unmapped = -1;
    if utf8(to) { return decode_text(src,to,out,false); }
    let units = unicode_units(to);
    if units != 0 { return encode_units(src,units,out); }
    let index = single_byte_index(to);
    if index >= 0 { return encode_single(src,index,out,document,unmapped); }
    if to == "replacement" {
        if src.len > unix::document_limit()-out.len { return false; }
        out.append(src);
        return true;
    }
    return encode_multibyte(src,to,out,document,unmapped);
}

fn identify(data: const u8[:], preferred: const u8[:], name: u8[>..]&) -> i64 {
    var offset = 0;
    if starts_with(data,"\xef\xbb\xbf") { name.append("utf-8"); offset = 3; }
    // The UTF-32LE prefix overlaps UTF-16LE.
    else if starts_with(data,"\xff\xfe\x00\x00") { name.append("utf-32le"); offset = 4; }
    else if starts_with(data,"\x00\x00\xfe\xff") { name.append("utf-32be"); offset = 4; }
    else if starts_with(data,"\xff\xfe") { name.append("utf-16le"); offset = 2; }
    else if starts_with(data,"\xfe\xff") { name.append("utf-16be"); offset = 2; }
    else if preferred.len > 0 { name.append(preferred); }
    else { name.append(detect(data)); }
    return offset;
}

fn decode(data: const u8[:], preferred: const u8[:], out: u8[>..]&,
          name: u8[>..]&, bom: bool&) -> bool {
    let offset = identify(data,preferred,name);
    bom = offset > 0;
    return decode_text(data[offset..],name,out,true);
}

// The file reader can keep a valid UTF-8 buffer. Copy source bytes only
// when transcoding or replacing malformed input changes their length.
fn decode_in_place(data: u8[>..]&, preferred: const u8[:], name: u8[>..]&, bom: bool&) -> bool {
    var start = 0;
    if !decode_window(data,preferred,name,bom,start) { return false; }
    if start > 0 {
        data[..data.len-start].move_from(data[start..]);
        data.pop_n(start);
    }
    return true;
}

fn decode_window(data: u8[>..]&, preferred: const u8[:], name: u8[>..]&, bom: bool&, start: i64&) -> bool {
    let offset = identify(data[start..],preferred,name);
    bom = offset != 0;
    start += offset;
    if utf8(name) && valid_utf8(data[start..]) { return true; }
    var raw: u8[>..] = [];
    raw.append(data[start..]);
    data.clear();
    start = 0;
    return decode_text(raw,name,data,true);
}

fn encode(text: const u8[:], name: const u8[:], bom: bool, out: u8[>..]&, document: bool = false) -> bool {
    if bom {
        if utf8(name) { out.append("\xef\xbb\xbf"); }
        if name == "utf-32le" || name == "UTF-32LE" { out.append("\xff\xfe\x00\x00"); }
        if name == "utf-32be" || name == "UTF-32BE" { out.append("\x00\x00\xfe\xff"); }
        if name == "utf-16le" || name == "UTF-16LE" { out.append("\xff\xfe"); }
        if name == "utf-16be" || name == "UTF-16BE" { out.append("\xfe\xff"); }
    }
    return from_utf8(text,name,out,document);
}
