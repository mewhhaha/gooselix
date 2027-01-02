// Characters of C text, for the reader of parser.c and the compiler of scanners.
namespace cc;
import std;

const SPACE = 1;
const WORD = 2;
const DIGIT = 4;
let CLASS: u8[256] = classes();

fn classes() -> u8[256] {
    var table: u8[256] = [0; 256];
    for ch in " \t\r\n\x0b\x0c" { table[ch] = SPACE; }
    for ch in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$" { table[ch] = WORD; }
    for ch in "0123456789" { table[ch] = WORD|DIGIT; }
    for ch in 128..256 { table[ch] = WORD; }
    return table;
}

fn hex_value(ch: u8) -> i64 {
    if ch >= '0' && ch <= '9' { return ch-'0'; }
    let low = ch|32;
    if low >= 'a' && low <= 'f' { return low-'a'+10; }
    -1
}

// The value after a backslash. \u and \U give code points, the rest give
// single units.
fn decode_escape(text: const u8[:], at: i64&, universal: bool&) -> i64 {
    let kind = text[at];
    at += 1;
    universal = kind == 'u' || kind == 'U';
    if kind == 'x' || universal {
        let limit = if kind == 'x' { 16 } else if kind == 'u' { 4 } else { 8 };
        var value = 0;
        var digits = 0;
        while digits < limit && at < text.len && hex_value(text[at]) >= 0 {
            value = value*16+hex_value(text[at]);
            at += 1;
            digits += 1;
        }
        return value;
    }
    if kind >= '0' && kind <= '7' {
        var value: i64 = kind-'0';
        for _ in 2 {
            if at >= text.len || text[at] < '0' || text[at] > '7' { break; }
            value = value*8+(text[at]-'0');
            at += 1;
        }
        return value;
    }
    match kind {
        'n' => '\n', 't' => '\t', 'r' => '\r', 'a' => 7, 'b' => 8, 'v' => 11, 'f' => 12, 'e' => 27,
        _ => kind,
    }
}
