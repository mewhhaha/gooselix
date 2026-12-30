// Bit masks for eight consecutive bytes. The high bit of each matching
// byte is set, so ctz(mask) / 8 locates the first match in a u64le load.
namespace lanes;

inline fn zero(word: u64) -> u64 {
    // Limit the sum to 0xfe per byte to keep carries out of adjacent bytes.
    const LOW: u64 = 0x7f7f7f7f7f7f7f7f;
    ~(((word & LOW) + LOW) | word | LOW)
}

inline fn control(word: u64) -> u64 {
    // Identify ASCII 0x00..0x1f. Starting each byte at 0x80 prevents
    // borrows, then the original high bits exclude non-ASCII bytes.
    const HIGH: u64 = 0x8080808080808080;
    const SPACE: u64 = 0x2020202020202020;
    ~(word | ((word | HIGH) - SPACE)) & HIGH
}
