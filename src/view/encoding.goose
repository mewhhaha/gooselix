// helix-view/src/document.rs -- on-disk encodings. The editor always
// addresses UTF-8 bytes. Transcode at the boundary, before opening a file
// for writing, so failed conversions cannot truncate a user's document.
namespace encoding;
import std;
import core.chars;
import platform.process;

fn valid_utf8(text: const u8[:]) -> bool {
    var p = 0;
    while p < text.len {
        if text[p] < 128 { p += 1; continue; }
        let _,q = hx::decode_char(text,p);
        if q <= p+1 { return false; }
        p = q;
    }
    return true;
}

// String::from_utf8_lossy replaces each maximal incomplete prefix with
// one U+FFFD. Never allow malformed subprocess bytes into document ranges
// or JSON responses. Preserve contiguous valid spans without re-encoding.
fn append_lossy(src: const u8[:], out: u8[>..]&) {
    var p = 0;
    var start = 0;
    while p < src.len {
        let b = src[p];
        if b < 128 { p += 1; continue; }
        let _,q = hx::decode_char(src,p);
        if q > p+1 { p = q; continue; }
        out.append(src[start..p]);
        push_utf8(out,0xfffd);
        p += 1;
        if b >= 224 && b <= 244 && p < src.len {
            let lo = if b == 224 { 160 } else if b == 240 { 144 } else { 128 };
            let hi = if b == 237 { 159 } else if b == 244 { 143 } else { 191 };
            if src[p] >= lo && src[p] <= hi {
                p += 1;
                if b >= 240 && p < src.len && (src[p]&192) == 128 { p += 1; }
            }
        }
        start = p;
    }
    out.append(src[start..]);
}

fn utf8(name: const u8[:]) -> bool {
    name == "utf-8" || name == "utf8" || name == "UTF-8" || name == "UTF8"
}

fn convert(src: const u8[:], from: const u8[:], to: const u8[:], out: u8[>..]&) -> bool {
    if utf8(from) && utf8(to) {
        if !valid_utf8(src) { return false; }
        out.append(src);
        return true;
    }
    var args: u8[>..] = [];
    // Only accept encoding names, not iconv's lossy //IGNORE modifier.
    for name in [from,to] {
        if name.len == 0 || name.len > 64 { return false; }
        for b in name { if b < 32 || b == '/' { return false; } }
    }
    format(args,"-f\0",from,"\0-t\0",to);
    var result: u8[>..] = [];
    if proc::run("iconv",args,"",src,result) != 0 { return false; }
    out.append(result);
    return true;
}

fn decode(data: const u8[:], preferred: const u8[:], out: u8[>..]&,
          name: u8[>..]&, bom: bool&) -> bool {
    var offset = 0;
    if starts_with(data,"\xef\xbb\xbf") { name.append("utf-8"); offset = 3; }
    // The UTF-32LE prefix overlaps UTF-16LE.
    else if starts_with(data,"\xff\xfe\x00\x00") { name.append("utf-32le"); offset = 4; }
    else if starts_with(data,"\x00\x00\xfe\xff") { name.append("utf-32be"); offset = 4; }
    else if starts_with(data,"\xff\xfe") { name.append("utf-16le"); offset = 2; }
    else if starts_with(data,"\xfe\xff") { name.append("utf-16be"); offset = 2; }
    else if preferred.len > 0 { name.append(preferred); }
    else if valid_utf8(data) { name.append("utf-8"); out.append(data); return true; }
    else { name.append("windows-1252"); }
    bom = offset > 0;
    if convert(data[offset..],name,"utf-8",out) { return true; }
    if preferred.len > 0 || bom { return false; }
    name.clear();
    name.append("iso-8859-1");
    return convert(data,name,"utf-8",out);
}

fn encode(text: const u8[:], name: const u8[:], bom: bool, out: u8[>..]&) -> bool {
    if bom {
        if utf8(name) { out.append("\xef\xbb\xbf"); }
        if name == "utf-32le" || name == "UTF-32LE" { out.append("\xff\xfe\x00\x00"); }
        if name == "utf-32be" || name == "UTF-32BE" { out.append("\x00\x00\xfe\xff"); }
        if name == "utf-16le" || name == "UTF-16LE" { out.append("\xff\xfe"); }
        if name == "utf-16be" || name == "UTF-16BE" { out.append("\xfe\xff"); }
    }
    return convert(text,"utf-8",name,out);
}
