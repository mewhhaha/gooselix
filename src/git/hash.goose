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
inline fn mix(round: i64, b: u32, c: u32, d: u32) -> u32 {
    if round < 20 { (d^(b & (c^d)))+0x5a827999 }
    else if round < 40 { (b^c^d)+0x6ed9eba1 }
    else if round < 60 { ((b & c) | (d & (b | c)))+0x8f1bbcdc }
    else { (b^c^d)+0xca62c1d6 }
}

fn sha1_blocks(state: u32[5]&, blocks: const u8[:]) {
    var w: u32[16] = [0;16];
    for chunk in blocks.len/64 {
        let bytes = blocks[chunk*64..chunk*64+64];
        var a = state[0];
        var b = state[1];
        var c = state[2];
        var d = state[3];
        var e = state[4];
        // All 80 rounds are unrolled.
        const for <start> in [0, 16, 32, 48, 64] {
            const for <i> in [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] {
                w[i] = if start == 0 { binary::u32be(bytes, i*4) }
                       else { rotl(w[(i+13) & 15]^w[(i+8) & 15]^w[(i+2) & 15]^w[i], 1) };
                let next = e+w[i]+mix(start+i, b, c, d)+rotl(a, 5);
                e = d;
                d = c;
                c = rotl(b, 30);
                b = a;
                a = next;
            }
        }
        state[0] += a;
        state[1] += b;
        state[2] += c;
        state[3] += d;
        state[4] += e;
    }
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
