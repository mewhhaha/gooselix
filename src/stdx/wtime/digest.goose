// mewhhaha/wtime src/runtime/digest.goose at 47afe324 (MIT).
// Redundant casts removed for the pinned Goose compiler.
namespace wrt;

import std;
import binary;

const ROUND: u32[64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

// Hash whole blocks of 64 bytes (FIPS 180-4, section 6.2).
fn sha256_blocks(state: u32[8]&, src: const u8[:]) {
    var w: u32[16] = [0;16];
    for chunk in src.len/64 {
        let bytes = src[chunk*64..chunk*64+64];
        var a = state[0];
        var b = state[1];
        var c = state[2];
        var d = state[3];
        var e = state[4];
        var f = state[5];
        var g = state[6];
        var h = state[7];
        // All 64 rounds are unrolled.
        const for <start> in [0, 16, 32, 48] {
            const for <i> in [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] {
                if start == 0 { w[i] = binary::u32be(bytes, i*4); }
                else {
                    let x = w[(i+1) & 15];
                    let y = w[(i+14) & 15];
                    w[i] += (rotr(x, 7)^rotr(x, 18)^(x >> 3))+w[(i+9) & 15]+(rotr(y, 17)^rotr(y, 19)^(y >> 10));
                }
                let t = h+(rotr(e, 6)^rotr(e, 11)^rotr(e, 25))+(g^(e & (f^g)))+ROUND[start+i]+w[i];
                h = g;
                g = f;
                f = e;
                e = d+t;
                d = c;
                let most = (a & b) | (c & (a | b));
                c = b;
                b = a;
                a = t+(rotr(a, 2)^rotr(a, 13)^rotr(a, 22))+most;
            }
        }
        state[0] += a;
        state[1] += b;
        state[2] += c;
        state[3] += d;
        state[4] += e;
        state[5] += f;
        state[6] += g;
        state[7] += h;
    }
}

// Keep wtime's block function and final padding. A streaming state
// also accepts the length-prefixed filenames and contents used by
// helix-loader, without assembling a copy of the complete workspace.
struct Sha256 {
    state: u32[8] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19],
    length: i64 = 0,
    pending: u8[64] = [0;64],
}

fn sha256_update(s: Sha256&, bytes: const u8[:]) {
    if bytes.len == 0 { return; }
    let used = s.length & 63;
    s.length += bytes.len;
    var start = 0;
    if used > 0 {
        start = min(64-used, bytes.len);
        s.pending[used..used+start].copy_from(bytes[..start]);
        if used+start < 64 { return; }
        sha256_blocks(s.state, s.pending);
    }
    let end = start+((bytes.len-start) & ~63);
    if end > start { sha256_blocks(s.state, bytes[start..end]); }
    s.pending[..bytes.len-end].copy_from(bytes[end..]);
}

fn sha256_finish(s: Sha256&, out: u8[>..]&) {
    var edge: u8[>..] = [];
    edge.append(s.pending[..s.length & 63]);
    edge.push(0x80);
    edge.resize(edge.len+(56-edge.len)%64, 0);
    binary::write_u64be(edge, (s.length as u64)*8);
    sha256_blocks(s.state, edge);
    for word in s.state { binary::write_u32be(out, word); }
}

fn sha256_pair(part1: const u8[:], part2: const u8[:], out: u8[>..]&) {
    var s = Sha256 {};
    sha256_update(s, part1);
    sha256_update(s, part2);
    sha256_finish(s, out);
}

fn sha256(src: const u8[:], out: u8[>..]&) {
    sha256_pair(src, [], out);
}

fn digest_hex(digest: const u8[:], out: u8[>..]&) {
    let hex = "0123456789abcdef";
    for b in digest { out.push(hex[b >> 4]); out.push(hex[b & 15]); }
}

fn sha256_hex(src: const u8[:], out: u8[>..]&) {
    var digest: u8[>..] = [];
    sha256_pair(src, [], digest);
    digest_hex(digest, out);
}
