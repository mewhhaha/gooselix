// Fixed Huffman DEFLATE in a zlib wrapper (RFC 1950/1951). Cursor canvases
// consist almost entirely of repeated RGBA pixels, so distance four handles
// both transparent space and solid fill without an arbitrary history table.
namespace kitty;
import std;
import binary;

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
    bits(dst, state, reverse, width);
}

let LENGTHS: i64[29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35,
    43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];

// A DEFLATE distance of four repeats the preceding RGBA pixel. The
// previous match may have ended between pixels, so compare byte offsets
// even when scanning an eight-byte group at a time.
fn repeated_bytes(data: const u8[:], at: i64) -> i64 {
    if at < 4 { return 0; }
    let end = min(data.len, at+258);
    var i = at;
    while i+8 <= end {
        let diff = binary::u64le(data, i) ^ binary::u64le(data, i-4);
        if diff != 0 { return i-at+ctz(diff)/8; }
        i += 8;
    }
    while i < end && data[i] == data[i-4] { i += 1; }
    return i-at;
}

fn compress_rgba(data: const u8[:], out: u8[>..]&) {
    out.push(0x78);
    out.push(0x01);
    var state = Bits {};
    bits(out, state, 3, 3);
    var a = 1;
    var b = 0;
    var i = 0;
    while i < data.len {
        let length = repeated_bytes(data, i);
        if length >= 3 {
            var code = 28;
            while LENGTHS[code] > length { code -= 1; }
            huffman(out, state, 257+code);
            if code >= 8 && code < 28 { bits(out, state, length-LENGTHS[code], code/4-1); }
            bits(out, state, 24, 5);
            // Accumulate Adler-32 while the bytes are already in hand.
            // Each repeated group adds the same sum to A. Its contribution
            // to B increases by four times that sum for each following group.
            let groups = length/4;
            if groups != 0 {
                let x = data[i] as i64;
                let y = data[i+1] as i64;
                let z = data[i+2] as i64;
                let w = data[i+3] as i64;
                let sum = x+y+z+w;
                b += groups*(4*a+4*x+3*y+2*z+w+2*(groups-1)*sum);
                a += groups*sum;
                i += 4*groups;
            }
            for _ in length%4 { a += data[i]; b += a; i += 1; }
        } else {
            huffman(out, state, data[i]);
            a += data[i];
            b += a;
            i += 1;
        }
    }
    huffman(out, state, 256);
    if state.count > 0 { out.push(state.value as u8); }
    // Frames are bounded to 1 MiB. Both sums fit comfortably in i64
    // before reduction, including a completely opaque white canvas.
    a %= 65521;
    b %= 65521;
    out.push((b>>8) as u8);
    out.push((b&255) as u8);
    out.push((a>>8) as u8);
    out.push((a&255) as u8);
}
