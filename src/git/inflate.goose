// zlib streams (RFC 1950 and 1951) of loose objects and pack entries.
// Damaged input ends with a status. It never writes past the size that
// the object header announced, so a small file cannot expand without bound.
namespace git;

import std;
import binary;
import platform.linux;

// Full means that the output is complete but the stream continues.
enum Inflated { End, Full, Truncated, Corrupt }

let WINDOW = 65536;
// Largest tables for 288 literal codes at 10 bits and 32 distances at 8.
let LITERAL_BITS = 10;
let DISTANCE_BITS = 8;
let LITERAL_TABLE = 1334;
let DISTANCE_TABLE = 402;

// Packs are too large to keep in Wasm memory. Read a bounded window at
// an explicit offset, so that several readers can share a descriptor.
struct Inflater {
    fd: i64 = -1, next: i64 = 0, end: i64 = 0,
    window: u8[8+WINDOW] = [0;8+WINDOW], at: i64 = 0, filled: i64 = 0,
    bits: u64 = 0, count: i64 = 0,
    failed: bool = false,
    literals: u32[LITERAL_TABLE] = [0;LITERAL_TABLE],
    distances: u32[DISTANCE_TABLE] = [0;DISTANCE_TABLE],
    fixed: bool = false,
}

fn open_stream(z: Inflater&, fd: i64, start: i64, end: i64) {
    z.fd = fd;
    z.next = start;
    z.end = end;
    z.at = 0;
    z.filled = 0;
    z.bits = 0;
    z.count = 0;
    z.failed = false;
}

// Keep the eight bytes in front of the cursor. The bit buffer may hold
// them already, and a stored block has to return them.
fn fill_window(z: Inflater&, hint: i64) -> bool {
    let start = max(z.at-8, 0);
    z.window[..z.filled-start].move_from(z.window[start..z.filled]);
    z.filled -= start;
    z.at -= start;
    let size = min(z.end-z.next, clamp(hint, 64, WINDOW-z.filled));
    if size <= 0 { return false; }
    let n = unix::hx_pread(z.window[z.filled..z.filled+size], z.fd, z.next);
    if n <= 0 { z.failed = n < 0; z.next = z.end; return false; }
    z.next += n;
    z.filled += n;
    true
}

fn add_bytes(z: Inflater&) {
    while z.count <= 56 {
        if z.at == z.filled && !fill_window(z, WINDOW) { return; }
        z.bits |= (z.window[z.at] as u64) << z.count;
        z.at++;
        z.count += 8;
    }
}

fn take_bits(z: Inflater&, n: i64) -> i64 {
    if z.count < n { add_bytes(z); }
    let value = (z.bits & (((1 as u64) << n)-1)) as i64;
    z.bits >>= n;
    z.count -= n;
    value
}

// A table entry holds the width of its code, the number of extra bits,
// what to do and a value: a literal byte, a base length or a base
// distance. Longer codes continue in a second table at that value.
let BASE: u32 = 0x100;
let STOP: u32 = 0x200;
let MORE: u32 = 0x300;
let INVALID: u32 = 0x400;
let KIND: u32 = 0x700;

let LENGTH_BASE: u16[31] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258, 0, 0];
let LENGTH_EXTRA: u8[31] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0, 0, 0];
let DISTANCE_BASE: u16[32] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                              4097, 6145, 8193, 12289, 16385, 24577, 0, 0];

enum Alphabet { Lengths, Literals, Distances }

fn symbol_entry(kind: Alphabet, symbol: i64) -> u32 {
    if kind == Alphabet.Lengths { return (symbol as u32) << 16; }
    if kind == Alphabet.Distances {
        if symbol > 29 { return INVALID; }
        let extra = max(symbol/2-1, 0) as u32;
        return ((DISTANCE_BASE[symbol] as u32) << 16) | BASE | (extra << 4);
    }
    if symbol < 256 { return (symbol as u32) << 16; }
    if symbol == 256 { return STOP; }
    if symbol > 285 { return INVALID; }
    ((LENGTH_BASE[symbol-257] as u32) << 16) | BASE | ((LENGTH_EXTRA[symbol-257] as u32) << 4)
}

// The same codes are valid as in zlib: only a single one-bit code may
// leave part of the code space unused.
fn build_table(kind: Alphabet, widths: const u8[:], table: u32[:], root: i64) -> bool {
    var counts: i64[16] = [0;16];
    for w in widths { counts[w]++; }
    var longest = 15;
    while longest > 0 && counts[longest] == 0 { longest--; }
    for &entry in table[..1 << root] { entry = INVALID | 1; }
    if longest == 0 { return true; }
    var left = 1;
    for w in 1..16 {
        left = left*2-counts[w];
        if left < 0 { return false; }
    }
    if left > 0 && (kind == Alphabet.Lengths || longest != 1) { return false; }

    var starts: i64[16] = [0;16];
    for w in 2..16 { starts[w] = starts[w-1]+counts[w-1]; }
    var sorted: u16[288] = [0;288];
    for w, symbol in widths {
        if w == 0 { continue; }
        sorted[starts[w]] = symbol as u16;
        starts[w]++;
    }
    // Codes arrive with their first bit lowest. Count upwards from the
    // top bit instead of reversing each one.
    var code = 0;
    var next = 0;
    var end = 1 << root;
    var prefix = -1;
    var start = 0;
    var extra = 0;
    for width in 1..longest+1 {
        for used in counts[width] {
            let entry = symbol_entry(kind, sorted[next]);
            next++;
            if width <= root {
                var i = code;
                while i < 1 << root { table[i] = entry | (width as u32); i += 1 << width; }
            } else {
                if code & ((1 << root)-1) != prefix {
                    prefix = code & ((1 << root)-1);
                    start = end;
                    extra = width-root;
                    // The table must hold every longer code with this prefix.
                    var room = (1 << extra)-(counts[width]-used);
                    while room > 0 && extra+root < longest {
                        extra++;
                        room = room*2-counts[extra+root];
                    }
                    end += 1 << extra;
                    if end > table.len { return false; }
                    table[prefix] = MORE | ((start as u32) << 16) | ((extra as u32) << 4) | (root as u32);
                }
                var i = code >> root;
                while i < 1 << extra { table[start+i] = entry | ((width-root) as u32); i += 1 << (width-root); }
            }
            var bit = 1 << (width-1);
            while bit > 0 && code & bit != 0 { bit >>= 1; }
            code = if bit == 0 { 0 } else { (code & (bit-1)) | bit };
        }
    }
    true
}

// Read the code widths of a dynamic block.
let WIDTH_ORDER: u8[19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

fn dynamic_tables(z: Inflater&) -> bool {
    let literals = take_bits(z, 5)+257;
    let distances = take_bits(z, 5)+1;
    let coded = take_bits(z, 4)+4;
    if literals > 286 || distances > 30 { return false; }
    var widths: u8[320] = [0;320];
    for i in coded { widths[WIDTH_ORDER[i]] = take_bits(z, 3) as u8; }
    var table: u32[128] = [0;128];
    if z.count < 0 || !build_table(Alphabet.Lengths, widths[..19], table[..], 7) { return false; }
    let total = literals+distances;
    var n = 0;
    while n < total {
        if z.count < 14 { add_bytes(z); }
        let entry = table[z.bits & 127];
        if entry & KIND == INVALID { return false; }
        let _ = take_bits(z, entry & 15);
        let symbol = (entry >> 16) as i64;
        if symbol < 16 { widths[n] = symbol as u8; n++; continue; }
        if symbol == 16 && n == 0 { return false; }
        let value = if symbol == 16 { widths[n-1] } else { 0 };
        let count = if symbol == 16 { 3+take_bits(z, 2) } else if symbol == 17 { 3+take_bits(z, 3) }
                    else { 11+take_bits(z, 7) };
        if z.count < 0 || n+count > total { return false; }
        for &w in widths[n..n+count] { w = value; }
        n += count;
    }
    if z.count < 0 || widths[256] == 0 { return false; }
    z.fixed = false;
    build_table(Alphabet.Literals, widths[..literals], z.literals[..], LITERAL_BITS) &&
        build_table(Alphabet.Distances, widths[literals..total], z.distances[..], DISTANCE_BITS)
}

fn fixed_tables(z: Inflater&) {
    if z.fixed { return; }
    var widths: u8[288] = [8;288];
    for &w in widths[144..256] { w = 9; }
    for &w in widths[256..280] { w = 7; }
    let _ = build_table(Alphabet.Literals, widths[..], z.literals[..], LITERAL_BITS);
    for &w in widths[..32] { w = 5; }
    let _ = build_table(Alphabet.Distances, widths[..32], z.distances[..], DISTANCE_BITS);
    z.fixed = true;
}

fn copy_match(out: u8[:], at: i64, distance: i64, count: i64) {
    var from = at-distance;
    var to = at;
    let end = at+count;
    // Whole words may run past the match, never past the output.
    if distance >= 8 && end+8 <= out.len {
        while to < end {
            out[to..to+8].move_from(out[from..from+8]);
            from += 8;
            to += 8;
        }
        return;
    }
    while to < end { out[to] = out[from]; from++; to++; }
}

// Decode symbols into out from position at. Return the new position.
fn inflate_codes(z: Inflater&, out: u8[:], start: i64) -> i64, Inflated {
    var at = start;
    loop {
        // One length and distance take at most 48 bits.
        if z.count < 48 {
            if z.at+8 <= z.filled {
                z.bits |= binary::u64le(z.window, z.at) << z.count;
                z.at += (63-z.count) >> 3;
                z.count |= 56;
            } else { add_bytes(z); }
        }
        var entry = z.literals[z.bits & ((1 << LITERAL_BITS)-1)];
        if entry & KIND == MORE {
            z.bits >>= LITERAL_BITS;
            z.count -= LITERAL_BITS;
            entry = z.literals[(entry >> 16)+(z.bits & (((1 as u64) << ((entry >> 4) & 15))-1))];
        }
        let width = entry & 15;
        z.bits >>= width;
        z.count -= width;
        if z.count < 0 { return at, Inflated.Truncated; }
        if entry & KIND == 0 {
            if at == out.len { return at, Inflated.Full; }
            out[at] = (entry >> 16) as u8;
            at++;
            continue;
        }
        if entry & KIND == STOP { return at, Inflated.End; }
        if entry & KIND == INVALID { return at, Inflated.Corrupt; }
        let count = ((entry >> 16) as i64)+take_bits(z, (entry >> 4) & 15);

        entry = z.distances[z.bits & ((1 << DISTANCE_BITS)-1)];
        if entry & KIND == MORE {
            z.bits >>= DISTANCE_BITS;
            z.count -= DISTANCE_BITS;
            entry = z.distances[(entry >> 16)+(z.bits & (((1 as u64) << ((entry >> 4) & 15))-1))];
        }
        z.bits >>= entry & 15;
        z.count -= entry & 15;
        if z.count >= 0 && entry & KIND == INVALID { return at, Inflated.Corrupt; }
        let distance = ((entry >> 16) as i64)+take_bits(z, (entry >> 4) & 15);
        if z.count < 0 { return at, Inflated.Truncated; }
        if distance > at { return at, Inflated.Corrupt; }
        let length = min(count, out.len-at);
        copy_match(out, at, distance, length);
        at += length;
        if length < count { return at, Inflated.Full; }
    }
}

fn inflate_stored(z: Inflater&, out: u8[:], start: i64) -> i64, Inflated {
    let _ = take_bits(z, z.count & 7);
    let count = take_bits(z, 16);
    let check = take_bits(z, 16);
    if z.count < 0 { return start, Inflated.Truncated; }
    if count^check != 0xffff { return start, Inflated.Corrupt; }
    // The bit buffer holds whole bytes now. Read them again below.
    z.at -= z.count >> 3;
    z.bits = 0;
    z.count = 0;
    var at = start;
    let end = start+count;
    while at < end {
        if at == out.len { return at, Inflated.Full; }
        if z.at == z.filled && !fill_window(z, WINDOW) { return at, Inflated.Truncated; }
        let n = min(min(end, out.len)-at, z.filled-z.at);
        out[at..at+n].move_from(z.window[z.at..z.at+n]);
        z.at += n;
        at += n;
    }
    return at, Inflated.End;
}

fn adler32(data: const u8[:]) -> i64 {
    var a = 1;
    var b = 0;
    var at = 0;
    while at < data.len {
        // The largest count for which b fits into 32 bits.
        let end = min(at+5552, data.len);
        for byte in data[at..end] { a += byte; b += a; }
        a %= 65521;
        b %= 65521;
        at = end;
    }
    (b << 16) | a
}

// Fill out, which must have the size of the object. Return the number
// of bytes written.
fn inflate(z: Inflater&, out: u8[:]) -> i64, Inflated {
    // A pack entry follows its header in the window.
    if z.at == z.filled { let _ = fill_window(z, out.len+(out.len >> 8)+64); }
    let head = (take_bits(z, 8) << 8) | take_bits(z, 8);
    if z.count < 0 { return 0, Inflated.Truncated; }
    // Deflate with a window of up to 32 KiB and no preset dictionary.
    if head%31 != 0 || head & 0x0f20 != 0x0800 || head > 0x7fff { return 0, Inflated.Corrupt; }
    var at = 0;
    var last = false;
    while !last {
        last = take_bits(z, 1) == 1;
        let kind = take_bits(z, 2);
        if z.count < 0 { return at, Inflated.Truncated; }
        var status = Inflated.Corrupt;
        if kind == 0 { at, status = inflate_stored(z, out, at); }
        else if kind == 1 {
            fixed_tables(z);
            at, status = inflate_codes(z, out, at);
        } else if kind == 2 {
            if !dynamic_tables(z) { return at, if z.count < 0 { Inflated.Truncated } else { Inflated.Corrupt }; }
            at, status = inflate_codes(z, out, at);
        }
        if status != Inflated.End { return at, status; }
    }
    let _ = take_bits(z, z.count & 7);
    var sum = 0;
    for _ in 4 { sum = (sum << 8) | take_bits(z, 8); }
    if z.count < 0 { return at, Inflated.Truncated; }
    return at, if sum == adler32(out[..at]) { Inflated.End } else { Inflated.Corrupt };
}
