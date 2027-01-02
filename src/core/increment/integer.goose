// Port of helix-core/src/increment/integer.rs.
namespace increment;

import std;

// The Rust implementation uses signed and unsigned 128-bit parsing. Four
// little-endian 32-bit words let us keep its boundaries on wasm64.
struct Integer { words: i64[4] = [0; 4] }
const MASK = 0xFFFFFFFF;
const SIGN = 0x80000000;

fn negative(v: Integer) -> bool { v.words[3] >= SIGN }
fn zero(v: Integer) -> bool { (v.words[0] | v.words[1] | v.words[2] | v.words[3]) == 0 }

fn negate(v: Integer&) {
    var carry = 1;
    for &w in v.words {
        let n = (w ^ MASK) + carry;
        w = n & MASK;
        carry = n >> 32;
    }
}

fn add_saturating(v: Integer&, amount: i64) {
    let sign = negative(v);
    var carry = amount;
    for &w in v.words {
        let n = w + (carry & MASK);
        w = n & MASK;
        carry = (carry >> 32) + (n >> 32);
    }
    if sign == (amount < 0) && sign != negative(v) {
        if sign { v.words = [0, 0, 0, SIGN]; }
        else { v.words = [MASK, MASK, MASK, SIGN - 1]; }
    }
}

fn add_digit(v: Integer&, digit: i64, base: i64) -> bool {
    var carry = digit;
    for &w in v.words {
        let n = w * base + carry;
        w = n & MASK;
        carry = n >> 32;
    }
    return carry == 0;
}

fn pop_digit(v: Integer&, base: i64) -> i64 {
    var remainder = 0;
    for i in 4 {
        let n = (remainder << 32) + v.words[3 - i];
        v.words[3 - i] = n / base;
        remainder = n % base;
    }
    return remainder;
}

// Copy [start,end) of the formatted number, excluding separators. Only
// the significant digits are buffered. Prefixes and zero padding can
// change length independently when the result crosses zero.
fn write_digits(digits: const u8[:], prefix: const u8[:], total: i64,
                start: i64, end: i64, out: u8[>..]&) {
    if start < prefix.len { out.append(prefix[start..min(end, prefix.len)]); }
    let first = total-digits.len;
    for _ in max(start, prefix.len)..min(end, first) { out.push('0'); }
    for i in max(start, first)..end { out.push(digits[total-1-i]); }
}

// The Rust implementation stores each separator's distance from the
// right. Equivalently, shift each run by the change in digit count. Walk
// the input left-to-right so a million underscores still take one append.
fn format_integer(text: const u8[:], digits: const u8[:], prefix: const u8[:],
                  original: i64, width: i64, first: i64, out: u8[>..]&, limit: i64) -> bool {
    let total = prefix.len+max(width, digits.len);
    // Reserve all digits first, then account for each copied separator
    // run. A carry may repeat a long run several times.
    var remaining = limit-out.len-total;
    if remaining < 0 { return false; }
    var written = 0;
    var at = first+total-original;
    var p = first;
    while p < text.len {
        let start = p;
        while p < text.len && text[p] == '_' { p += 1; }
        let end = p;
        while p < text.len && text[p] != '_' { p += 1; }
        let spacing = p-end;
        // A carry can add whole groups. Repeat the leftmost run only
        // between digits, never between the prefix and its first digit.
        if start == first && total > original {
            var next = at;
            while next > prefix.len+spacing { next -= spacing; }
            while next < at {
                remaining -= end-start;
                if remaining < 0 { return false; }
                write_digits(digits, prefix, total, written, next, out);
                out.append(text[start..end]);
                written = next;
                next += spacing;
            }
        }
        if at > 0 {
            remaining -= end-start;
            if remaining < 0 { return false; }
            write_digits(digits, prefix, total, written, at, out);
            out.append(text[start..end]);
            written = at;
        }
        at += spacing;
    }
    write_digits(digits, prefix, total, written, total, out);
    return true;
}

fn integer(text: const u8[:], amount: i64, out: u8[>..]&, limit: i64) -> bool, bool {
    if text.len == 0 || text[0] == '_' || text[text.len - 1] == '_' { return false, true; }
    var base = 10;
    if starts_with(text, "0x") { base = 16; }
    else if starts_with(text, "0o") { base = 8; }
    else if starts_with(text, "0b") { base = 2; }
    let start = if base == 10 { 0 } else { 2 };
    var value = Integer {};
    var sign = false;
    var width = 0;
    var zero_fill = base != 10;
    var upper = 0;
    var first = text.len;
    for i in start..text.len {
        let ch = text[i];
        if ch == '_' { first = min(first, i); continue; }
        if width == 0 && (ch == '+' || (ch == '-' && base == 10)) {
            sign = ch == '-';
            width += 1;
            continue;
        }
        let digit = ascii::hex_value(ch);
        if digit < 0 || digit >= base || !add_digit(value, digit, base) { return false, true; }
        if width == 0 || (width == 1 && sign) { zero_fill = zero_fill || ch == '0'; }
        if ch >= 'A' && ch <= 'F' { upper += 1; }
        else if ch >= 'a' && ch <= 'f' { upper -= 1; }
        width += 1;
    }
    if width == 0 || text[text.len - 1] == '+' || text[text.len - 1] == '-' { return false, true; }
    let original = start+width;
    if base == 10 {
        if negative(value) && (!sign || value.words != [0, 0, 0, SIGN]) { return false, true; }
        if sign { negate(value); }
        if negative(value) { width -= 1; }
    }
    add_saturating(value, amount);
    if base != 10 && negative(value) { value = Integer {}; }
    let minus = negative(value);
    if minus { negate(value); }
    let alphabet = if upper > 0 { "0123456789ABCDEF" } else { "0123456789abcdef" };
    var digits: u8[..128] = [];
    while true {
        digits.push(alphabet[pop_digit(value, base)]);
        if zero(value) { break; }
    }
    let prefix = if minus { "-" } else { text[..start] };
    let fits = format_integer(text, digits, prefix, original, if zero_fill { width } else { 0 }, first, out, limit);
    return true, fits;
}
