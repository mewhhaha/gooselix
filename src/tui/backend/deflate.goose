// Fixed Huffman DEFLATE in a zlib wrapper (RFC 1950/1951). Cursor canvases
// consist almost entirely of repeated RGBA pixels, so distance four handles
// both transparent space and solid fill without an arbitrary history table.
namespace kitty;
import std;

struct Bits { value: i64 = 0, count: i64 = 0 }

fn bits(dst: u8[>..]&, state: Bits&, value: i64, width: i64) {
    state.value |= value << state.count;
    state.count += width;
    while state.count >= 8 {
        dst.push((state.value & 255) as u8);
        state.value >>= 8;
        state.count -= 8;
    }
}

fn huffman(dst: u8[>..]&, state: Bits&, symbol: i64) {
    let code = if symbol < 144 { 48+symbol } else if symbol < 256 { 400+symbol-144 }
               else if symbol < 280 { symbol-256 } else { 192+symbol-280 };
    let width = if symbol < 144 { 8 } else if symbol < 256 { 9 }
                else if symbol < 280 { 7 } else { 8 };
    var reverse = 0;
    for j in width { reverse = (reverse << 1) | ((code >> j) & 1); }
    bits(dst,state,reverse,width);
}

let LENGTHS: i64[29] = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,
    43,51,59,67,83,99,115,131,163,195,227,258];

fn compress_rgba(data: const u8[:], out: u8[>..]&) {
    out.push(0x78);
    out.push(0x01);
    var state = Bits {};
    bits(out,state,3,3);
    var i = 0;
    while i < data.len {
        var length = 0;
        if i >= 4 {
            let limit = min(data.len-i,258);
            while length < limit && data[i+length] == data[i+length-4] { length += 1; }
        }
        if length >= 3 {
            var code = 28;
            while LENGTHS[code] > length { code -= 1; }
            huffman(out,state,257+code);
            if code >= 8 && code < 28 { bits(out,state,length-LENGTHS[code],code/4-1); }
            bits(out,state,24,5);
            i += length;
        } else {
            huffman(out,state,data[i]);
            i += 1;
        }
    }
    huffman(out,state,256);
    if state.count > 0 { out.push(state.value as u8); }
    var a = 1;
    var b = 0;
    for byte in data {
        a += byte;
        if a >= 65521 { a -= 65521; }
        b += a;
        if b >= 65521 { b -= 65521; }
    }
    out.push((b>>8) as u8);
    out.push((b&255) as u8);
    out.push((a>>8) as u8);
    out.push((a&255) as u8);
}
