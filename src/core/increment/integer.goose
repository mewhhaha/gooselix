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
        if sign { v.words = [0,0,0,SIGN]; }
        else { v.words = [MASK,MASK,MASK,SIGN - 1]; }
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

// Count separator positions in digits from the right. Repeated underscores
// share a position, so growth repeats the complete leftmost group.
fn format_integer(text: const u8[:], digits: const u8[:], prefix: i64, out: u8[>..]&) {
    var separators: i64[>..] = [];
    var from_right = 0;
    for i in text.len {
        if text[text.len - 1 - i] == '_' {
            if from_right < digits.len { separators.push(from_right); }
        } else { from_right += 1; }
    }
    if digits.len + separators.len > text.len && separators.len > 0 {
        let last = separators.len - 1;
        var start = last;
        while start > 0 && separators[start - 1] == separators[last] { start -= 1; }
        let spacing = separators[last] - (if start > 0 { separators[start - 1] } else { 0 });
        var idx = separators[last] + spacing;
        while spacing > 0 && idx < digits.len - prefix {
            for _ in last - start + 1 { separators.push(idx); }
            idx += spacing;
        }
    }
    var n = separators.len;
    for i in digits.len {
        let idx = digits.len - 1 - i;
        out.push(digits[idx]);
        while n > 0 && separators[n - 1] == idx { out.push('_'); n -= 1; }
    }
}

fn integer(text: const u8[:], amount: i64, out: u8[>..]&) -> bool {
    if text.len == 0 || text[0] == '_' || text[text.len - 1] == '_' { return false; }
    var base = 10;
    if starts_with(text,"0x") { base = 16; }
    else if starts_with(text,"0o") { base = 8; }
    else if starts_with(text,"0b") { base = 2; }
    let start = if base == 10 { 0 } else { 2 };
    var value = Integer {};
    var sign = false;
    var width = 0;
    var zero_fill = base != 10;
    var upper = 0;
    for i in start..text.len {
        let ch = text[i];
        if ch == '_' { continue; }
        if width == 0 && (ch == '+' || (ch == '-' && base == 10)) {
            sign = ch == '-';
            width += 1;
            continue;
        }
        let digit = ascii::hex_value(ch);
        if digit < 0 || digit >= base || !add_digit(value,digit,base) { return false; }
        if width == 0 || (width == 1 && sign) { zero_fill = zero_fill || ch == '0'; }
        if ch >= 'A' && ch <= 'F' { upper += 1; }
        else if ch >= 'a' && ch <= 'f' { upper -= 1; }
        width += 1;
    }
    if width == 0 || text[text.len - 1] == '+' || text[text.len - 1] == '-' { return false; }
    if base == 10 {
        if negative(value) && (!sign || value.words != [0,0,0,SIGN]) { return false; }
        if sign { negate(value); }
        if negative(value) { width -= 1; }
    }
    add_saturating(value,amount);
    if base != 10 && negative(value) { value = Integer {}; }
    let minus = negative(value);
    if minus { negate(value); }
    let alphabet = if upper > 0 { "0123456789ABCDEF" } else { "0123456789abcdef" };
    var digits: u8[>..] = [];
    while true {
        digits.push(alphabet[pop_digit(value,base)]);
        if zero(value) { break; }
    }
    while zero_fill && digits.len < width { digits.push('0'); }
    if minus { digits.push('-'); }
    if base != 10 { digits.push(text[1]); digits.push('0'); }
    format_integer(text,digits,if minus { 1 } else { start },out);
    return true;
}
