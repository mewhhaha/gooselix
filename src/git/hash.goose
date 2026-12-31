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
    if text.len != size*2 { return id,false; }
    for c, i in text {
        let value = hex_value(c);
        if value < 0 { return Id {},false; }
        id.bytes[i/2] = id.bytes[i/2]*16+(value as u8);
    }
    return id,true;
}

// The caller has checked that size bytes are available.
fn id_at(data: const u8[:], at: i64, size: i64) -> Id {
    var id = Id {};
    copy_from(id.bytes[..size],data[at..at+size]);
    id
}

fn write_id(out: u8[>..]&, id: Id, size: i64) { wrt::digest_hex(id.bytes[..size],out); }

fn null_id(id: Id) -> bool { id == Id {} }

// Standard SHA-1 message blocks (FIPS 180-4, section 6.1).
fn sha1_blocks(state: u32[5]&, blocks: const u8[:]) {
    var words: u32[80] = [0;80];
    for chunk in blocks.len/64 {
        for i in 16 { words[i] = binary::u32be(blocks,chunk*64+i*4); }
        for i in 16..80 {
            let v = words[i-3]^words[i-8]^words[i-14]^words[i-16];
            words[i] = (v << 1) | (v >> 31);
        }
        var a = state[0];
        var b = state[1];
        var c = state[2];
        var d = state[3];
        var e = state[4];
        for i in 80 {
            var f: u32 = 0;
            if i < 20 { f = 0x5a827999+((b & c) | (~b & d)); }
            else if i < 40 { f = 0x6ed9eba1+(b^c^d); }
            else if i < 60 { f = 0x8f1bbcdc+((b & c) | (b & d) | (c & d)); }
            else { f = 0xca62c1d6+(b^c^d); }
            let t = ((a << 5) | (a >> 27))+f+e+words[i];
            e = d;
            d = c;
            c = (b << 30) | (b >> 2);
            b = a;
            a = t;
        }
        state[0] += a;
        state[1] += b;
        state[2] += c;
        state[3] += d;
        state[4] += e;
    }
}

fn sha1_start() -> u32[5] { [0x67452301,0xefcdab89,0x98badcfe,0x10325476,0xc3d2e1f0] }

// Hash the last bytes of a message with the given length.
fn sha1_finish(state: u32[5]&, rest: const u8[:], length: i64, out: u8[>..]&) {
    var edge: u8[>..] = [];
    edge.append(rest);
    edge.push(0x80);
    edge.resize(edge.len+(56-edge.len)%64,0);
    binary::write_u64be(edge,(length as u64)*8);
    sha1_blocks(state,edge);
    for value in state { binary::write_u32be(out,value); }
}

// Hash a short header followed by a document without joining them.
fn sha1_pair(head: const u8[:], data: const u8[:], out: u8[>..]&) {
    var state = sha1_start();
    var edge: u8[>..] = [];
    edge.append(head);
    let start = min(-head.len%64,data.len);
    edge.append(data[..start]);
    if edge.len%64 == 0 {
        let end = data.len-(data.len-start)%64;
        sha1_blocks(state,edge);
        sha1_blocks(state,data[start..end]);
        edge.clear();
        edge.append(data[end..]);
    }
    sha1_finish(state,edge,head.len+data.len,out);
}

fn hash_pair(head: const u8[:], data: const u8[:], size: i64, out: u8[>..]&) {
    if size == 32 { wrt::sha256_pair(head,data,out); } else { sha1_pair(head,data,out); }
}
