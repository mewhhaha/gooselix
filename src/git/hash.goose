// Object names: SHA-1, or SHA-256 with extensions.objectFormat.
namespace git;

import std;
import binary;
import stdx.wtime.digest;

// Names of both formats have the same type. SHA-1 leaves the rest zero.
let ID_LIMIT = 32;
struct Id { bytes: u8[ID_LIMIT] = [0;ID_LIMIT] }

fn hex_value(c: u8) -> i64 {
    if c >= '0' && c <= '9' { return c-'0'; }
    if c >= 'a' && c <= 'f' { return c-'a'+10; }
    if c >= 'A' && c <= 'F' { return c-'A'+10; }
    -1
}

fn parse_id(text: const u8[:], size: i64) -> Id, bool {
    var id = Id {};
    if text.len != size*2 { return id, false; }
    for c, i in text {
        let value = hex_value(c);
        if value < 0 { return Id {}, false; }
        id.bytes[i/2] = id.bytes[i/2]*16+(value as u8);
    }
    return id, true;
}

// The caller has checked that size bytes are available.
fn id_at(data: const u8[:], at: i64, size: i64) -> Id {
    var id = Id {};
    copy_from(id.bytes[..size], data[at..at+size]);
    id
}

fn write_id(out: u8[>..]&, id: Id, size: i64) { wrt::digest_hex(id.bytes[..size], out); }

fn null_id(id: Id) -> bool { id == Id {} }

// Standard SHA-1 message blocks (FIPS 180-4, section 6.1).
inline fn step(a: u32, b: u32&, e: u32&, mixed: u32) {
    e += ((a << 5) | (a >> 27))+mixed;
    b = (b << 30) | (b >> 2);
}
inline fn choose(b: u32, c: u32, d: u32) -> u32 { d^(b & (c^d)) }
inline fn parity(b: u32, c: u32, d: u32) -> u32 { b^c^d }
inline fn majority(b: u32, c: u32, d: u32) -> u32 { (b & c) | (d & (b | c)) }
inline fn expand(a: u32, b: u32, c: u32, d: u32) -> u32 {
    let v = a^b^c^d;
    (v << 1) | (v >> 31)
}

fn sha1_blocks(state: u32[5]&, blocks: const u8[:]) {
    var a = state[0];
    var b = state[1];
    var c = state[2];
    var d = state[3];
    var e = state[4];
    for chunk in blocks.len/64 {
        let bytes = blocks[chunk*64..chunk*64+64];
        var w0 = binary::u32be(bytes, 0);
        var w1 = binary::u32be(bytes, 4);
        var w2 = binary::u32be(bytes, 8);
        var w3 = binary::u32be(bytes, 12);
        var w4 = binary::u32be(bytes, 16);
        var w5 = binary::u32be(bytes, 20);
        var w6 = binary::u32be(bytes, 24);
        var w7 = binary::u32be(bytes, 28);
        var w8 = binary::u32be(bytes, 32);
        var w9 = binary::u32be(bytes, 36);
        var w10 = binary::u32be(bytes, 40);
        var w11 = binary::u32be(bytes, 44);
        var w12 = binary::u32be(bytes, 48);
        var w13 = binary::u32be(bytes, 52);
        var w14 = binary::u32be(bytes, 56);
        var w15 = binary::u32be(bytes, 60);
        let a0 = a;
        let b0 = b;
        let c0 = c;
        let d0 = d;
        let e0 = e;
        step(a, b, e, choose(b, c, d)+0x5a827999+w0);
        step(e, a, d, choose(a, b, c)+0x5a827999+w1);
        step(d, e, c, choose(e, a, b)+0x5a827999+w2);
        step(c, d, b, choose(d, e, a)+0x5a827999+w3);
        step(b, c, a, choose(c, d, e)+0x5a827999+w4);
        step(a, b, e, choose(b, c, d)+0x5a827999+w5);
        step(e, a, d, choose(a, b, c)+0x5a827999+w6);
        step(d, e, c, choose(e, a, b)+0x5a827999+w7);
        step(c, d, b, choose(d, e, a)+0x5a827999+w8);
        step(b, c, a, choose(c, d, e)+0x5a827999+w9);
        step(a, b, e, choose(b, c, d)+0x5a827999+w10);
        step(e, a, d, choose(a, b, c)+0x5a827999+w11);
        step(d, e, c, choose(e, a, b)+0x5a827999+w12);
        step(c, d, b, choose(d, e, a)+0x5a827999+w13);
        step(b, c, a, choose(c, d, e)+0x5a827999+w14);
        step(a, b, e, choose(b, c, d)+0x5a827999+w15);
        w0 = expand(w13, w8, w2, w0); step(e, a, d, choose(a, b, c)+0x5a827999+w0);
        w1 = expand(w14, w9, w3, w1); step(d, e, c, choose(e, a, b)+0x5a827999+w1);
        w2 = expand(w15, w10, w4, w2); step(c, d, b, choose(d, e, a)+0x5a827999+w2);
        w3 = expand(w0, w11, w5, w3); step(b, c, a, choose(c, d, e)+0x5a827999+w3);
        w4 = expand(w1, w12, w6, w4); step(a, b, e, parity(b, c, d)+0x6ed9eba1+w4);
        w5 = expand(w2, w13, w7, w5); step(e, a, d, parity(a, b, c)+0x6ed9eba1+w5);
        w6 = expand(w3, w14, w8, w6); step(d, e, c, parity(e, a, b)+0x6ed9eba1+w6);
        w7 = expand(w4, w15, w9, w7); step(c, d, b, parity(d, e, a)+0x6ed9eba1+w7);
        w8 = expand(w5, w0, w10, w8); step(b, c, a, parity(c, d, e)+0x6ed9eba1+w8);
        w9 = expand(w6, w1, w11, w9); step(a, b, e, parity(b, c, d)+0x6ed9eba1+w9);
        w10 = expand(w7, w2, w12, w10); step(e, a, d, parity(a, b, c)+0x6ed9eba1+w10);
        w11 = expand(w8, w3, w13, w11); step(d, e, c, parity(e, a, b)+0x6ed9eba1+w11);
        w12 = expand(w9, w4, w14, w12); step(c, d, b, parity(d, e, a)+0x6ed9eba1+w12);
        w13 = expand(w10, w5, w15, w13); step(b, c, a, parity(c, d, e)+0x6ed9eba1+w13);
        w14 = expand(w11, w6, w0, w14); step(a, b, e, parity(b, c, d)+0x6ed9eba1+w14);
        w15 = expand(w12, w7, w1, w15); step(e, a, d, parity(a, b, c)+0x6ed9eba1+w15);
        w0 = expand(w13, w8, w2, w0); step(d, e, c, parity(e, a, b)+0x6ed9eba1+w0);
        w1 = expand(w14, w9, w3, w1); step(c, d, b, parity(d, e, a)+0x6ed9eba1+w1);
        w2 = expand(w15, w10, w4, w2); step(b, c, a, parity(c, d, e)+0x6ed9eba1+w2);
        w3 = expand(w0, w11, w5, w3); step(a, b, e, parity(b, c, d)+0x6ed9eba1+w3);
        w4 = expand(w1, w12, w6, w4); step(e, a, d, parity(a, b, c)+0x6ed9eba1+w4);
        w5 = expand(w2, w13, w7, w5); step(d, e, c, parity(e, a, b)+0x6ed9eba1+w5);
        w6 = expand(w3, w14, w8, w6); step(c, d, b, parity(d, e, a)+0x6ed9eba1+w6);
        w7 = expand(w4, w15, w9, w7); step(b, c, a, parity(c, d, e)+0x6ed9eba1+w7);
        w8 = expand(w5, w0, w10, w8); step(a, b, e, majority(b, c, d)+0x8f1bbcdc+w8);
        w9 = expand(w6, w1, w11, w9); step(e, a, d, majority(a, b, c)+0x8f1bbcdc+w9);
        w10 = expand(w7, w2, w12, w10); step(d, e, c, majority(e, a, b)+0x8f1bbcdc+w10);
        w11 = expand(w8, w3, w13, w11); step(c, d, b, majority(d, e, a)+0x8f1bbcdc+w11);
        w12 = expand(w9, w4, w14, w12); step(b, c, a, majority(c, d, e)+0x8f1bbcdc+w12);
        w13 = expand(w10, w5, w15, w13); step(a, b, e, majority(b, c, d)+0x8f1bbcdc+w13);
        w14 = expand(w11, w6, w0, w14); step(e, a, d, majority(a, b, c)+0x8f1bbcdc+w14);
        w15 = expand(w12, w7, w1, w15); step(d, e, c, majority(e, a, b)+0x8f1bbcdc+w15);
        w0 = expand(w13, w8, w2, w0); step(c, d, b, majority(d, e, a)+0x8f1bbcdc+w0);
        w1 = expand(w14, w9, w3, w1); step(b, c, a, majority(c, d, e)+0x8f1bbcdc+w1);
        w2 = expand(w15, w10, w4, w2); step(a, b, e, majority(b, c, d)+0x8f1bbcdc+w2);
        w3 = expand(w0, w11, w5, w3); step(e, a, d, majority(a, b, c)+0x8f1bbcdc+w3);
        w4 = expand(w1, w12, w6, w4); step(d, e, c, majority(e, a, b)+0x8f1bbcdc+w4);
        w5 = expand(w2, w13, w7, w5); step(c, d, b, majority(d, e, a)+0x8f1bbcdc+w5);
        w6 = expand(w3, w14, w8, w6); step(b, c, a, majority(c, d, e)+0x8f1bbcdc+w6);
        w7 = expand(w4, w15, w9, w7); step(a, b, e, majority(b, c, d)+0x8f1bbcdc+w7);
        w8 = expand(w5, w0, w10, w8); step(e, a, d, majority(a, b, c)+0x8f1bbcdc+w8);
        w9 = expand(w6, w1, w11, w9); step(d, e, c, majority(e, a, b)+0x8f1bbcdc+w9);
        w10 = expand(w7, w2, w12, w10); step(c, d, b, majority(d, e, a)+0x8f1bbcdc+w10);
        w11 = expand(w8, w3, w13, w11); step(b, c, a, majority(c, d, e)+0x8f1bbcdc+w11);
        w12 = expand(w9, w4, w14, w12); step(a, b, e, parity(b, c, d)+0xca62c1d6+w12);
        w13 = expand(w10, w5, w15, w13); step(e, a, d, parity(a, b, c)+0xca62c1d6+w13);
        w14 = expand(w11, w6, w0, w14); step(d, e, c, parity(e, a, b)+0xca62c1d6+w14);
        w15 = expand(w12, w7, w1, w15); step(c, d, b, parity(d, e, a)+0xca62c1d6+w15);
        w0 = expand(w13, w8, w2, w0); step(b, c, a, parity(c, d, e)+0xca62c1d6+w0);
        w1 = expand(w14, w9, w3, w1); step(a, b, e, parity(b, c, d)+0xca62c1d6+w1);
        w2 = expand(w15, w10, w4, w2); step(e, a, d, parity(a, b, c)+0xca62c1d6+w2);
        w3 = expand(w0, w11, w5, w3); step(d, e, c, parity(e, a, b)+0xca62c1d6+w3);
        w4 = expand(w1, w12, w6, w4); step(c, d, b, parity(d, e, a)+0xca62c1d6+w4);
        w5 = expand(w2, w13, w7, w5); step(b, c, a, parity(c, d, e)+0xca62c1d6+w5);
        w6 = expand(w3, w14, w8, w6); step(a, b, e, parity(b, c, d)+0xca62c1d6+w6);
        w7 = expand(w4, w15, w9, w7); step(e, a, d, parity(a, b, c)+0xca62c1d6+w7);
        w8 = expand(w5, w0, w10, w8); step(d, e, c, parity(e, a, b)+0xca62c1d6+w8);
        w9 = expand(w6, w1, w11, w9); step(c, d, b, parity(d, e, a)+0xca62c1d6+w9);
        w10 = expand(w7, w2, w12, w10); step(b, c, a, parity(c, d, e)+0xca62c1d6+w10);
        w11 = expand(w8, w3, w13, w11); step(a, b, e, parity(b, c, d)+0xca62c1d6+w11);
        w12 = expand(w9, w4, w14, w12); step(e, a, d, parity(a, b, c)+0xca62c1d6+w12);
        w13 = expand(w10, w5, w15, w13); step(d, e, c, parity(e, a, b)+0xca62c1d6+w13);
        w14 = expand(w11, w6, w0, w14); step(c, d, b, parity(d, e, a)+0xca62c1d6+w14);
        w15 = expand(w12, w7, w1, w15); step(b, c, a, parity(c, d, e)+0xca62c1d6+w15);
        a += a0;
        b += b0;
        c += c0;
        d += d0;
        e += e0;
    }
    state[0] = a;
    state[1] = b;
    state[2] = c;
    state[3] = d;
    state[4] = e;
}

fn sha1_start() -> u32[5] { [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0] }

// Hash the last bytes of a message with the given length.
fn sha1_finish(state: u32[5]&, rest: const u8[:], length: i64, out: u8[>..]&) {
    var edge: u8[>..] = [];
    edge.append(rest);
    edge.push(0x80);
    edge.resize(edge.len+(56-edge.len)%64, 0);
    binary::write_u64be(edge, (length as u64)*8);
    sha1_blocks(state, edge);
    for value in state { binary::write_u32be(out, value); }
}

// Hash a short header followed by a document without joining them.
fn sha1_pair(head: const u8[:], data: const u8[:], out: u8[>..]&) {
    var state = sha1_start();
    var edge: u8[>..] = [];
    edge.append(head);
    let start = min(-head.len%64, data.len);
    edge.append(data[..start]);
    if edge.len%64 == 0 {
        let end = data.len-(data.len-start)%64;
        sha1_blocks(state, edge);
        sha1_blocks(state, data[start..end]);
        edge.clear();
        edge.append(data[end..]);
    }
    sha1_finish(state, edge, head.len+data.len, out);
}

fn hash_pair(head: const u8[:], data: const u8[:], size: i64, out: u8[>..]&) {
    if size == 32 { wrt::sha256_pair(head, data, out); } else { sha1_pair(head, data, out); }
}
