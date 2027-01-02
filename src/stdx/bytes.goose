// Compares whole words. `==` goes byte by byte, which takes ten times longer
// for the cells of a screen.
namespace bytes;
import binary;

fn same(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var at = 0;
    while at+32 <= a.len {
        let different = (binary::u64le(a, at) ^ binary::u64le(b, at)) |
                        (binary::u64le(a, at+8) ^ binary::u64le(b, at+8)) |
                        (binary::u64le(a, at+16) ^ binary::u64le(b, at+16)) |
                        (binary::u64le(a, at+24) ^ binary::u64le(b, at+24));
        if different != 0 { return false; }
        at += 32;
    }
    a[at..] == b[at..]
}
