// gix visits possible untracked destinations in Git object name order.
// Compute a blob name on the cleaned bytes, without re-opening the path,
// running a filter or writing an object into the user's repository.
namespace vcs;

import std;
import binary;
import stdx.wtime.digest;

// Standard SHA-1 message blocks (FIPS 180-4, section 6.1), used only to
// order candidates in repositories with 40-character object names.
fn git_blocks(state: u32[5]&, blocks: const u8[:]) {
    var words: u32[80] = [0;80];
    for chunk in blocks.len / 64 {
        for i in 16 { words[i] = binary::u32be(blocks, chunk * 64 + i * 4); }
        for i in 16..80 {
            let v = words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16];
            words[i] = (v << 1) | (v >> 31);
        }
        var a = state[0];
        var b = state[1];
        var c = state[2];
        var d = state[3];
        var e = state[4];
        for i in 80 {
            var f: u32 = 0;
            if i < 20 { f = 0x5a827999 + ((b & c) | (~b & d)); }
            else if i < 40 { f = 0x6ed9eba1 + (b ^ c ^ d); }
            else if i < 60 { f = 0x8f1bbcdc + ((b & c) | (b & d) | (c & d)); }
            else { f = 0xca62c1d6 + (b ^ c ^ d); }
            let t = ((a << 5) | (a >> 27)) + f + e + words[i];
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

fn blob_name(data: const u8[:], oid_length: i64, out: u8[>..]&) {
    out.clear();
    var edge: u8[>..] = [];
    format(edge, "blob ", data.len, "\x00");
    if oid_length == 64 { wrt::sha256_pair(edge, data, out); return; }
    var state: u32[5] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0];
    let length = edge.len + data.len;
    if length >= 64 {
        let start = 64 - edge.len;
        edge.append(data[..start]);
        git_blocks(state, edge);
        let end = data.len - length % 64;
        git_blocks(state, data[start..end]);
        edge.clear();
        edge.append(data[end..]);
    } else { edge.append(data); }
    edge.push(0x80);
    let bytes = if edge.len <= 56 { 56 } else { 120 };
    edge.resize(bytes, 0);
    binary::write_u64be(edge, (length as u64) * 8);
    git_blocks(state, edge);
    for value in state { binary::write_u32be(out, value); }
}
