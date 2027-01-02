// TOML 1.1 scalars used when loading editor settings through the same
// typed visitor as :set. Preserve the distinction between 1 and 1.0.
namespace toml;
import std;
import math;

// TOML 1.1 uses signed 64-bit integers. Signs and leading zeros are
// decimal-only syntax rules. Separators must be between two digits.
fn integer(raw: const u8[:]) -> i64, bool {
    if raw.len == 0 { return 0, false; }
    var base = 10;
    if starts_with(raw, "0x") { base = 16; }
    else if starts_with(raw, "0o") { base = 8; }
    else if starts_with(raw, "0b") { base = 2; }
    let signed = raw[0] == '-' || raw[0] == '+';
    let first = if base != 10 { 2 } else if signed { 1 } else { 0 };
    if first >= raw.len || (base == 10 && raw[first] == '0' && first+1 != raw.len) { return 0, false; }
    if parse_digit(raw[first], base) < 0 { return 0, false; }
    let digits = if base == 10 { raw } else { raw[first..] };
    if !contains(digits, '_') { return parse_int(digits, base); }
    var normalized: u8[>..] = [];
    for ch, i in digits {
        if ch != '_' { normalized.push(ch); }
        else if i+1 == digits.len || parse_digit(digits[i+1], base) < 0 { return 0, false; }
    }
    parse_int(normalized, base)
}

fn decimal_digits(raw: const u8[:], at: i64) -> i64 {
    if at >= raw.len || !ascii::is_digit(raw[at]) { return -1; }
    var p = at+1;
    while p < raw.len {
        if raw[p] == '_' {
            if p+1 == raw.len || !ascii::is_digit(raw[p+1]) { return -1; }
            p += 1;
        } else if !ascii::is_digit(raw[p]) { break; }
        p += 1;
    }
    p
}

fn float_value(raw: const u8[:]) -> f64, bool {
    if raw.len == 0 { return 0.0, false; }
    let at = if raw[0] == '-' || raw[0] == '+' { 1 } else { 0 };
    if raw[at..] == "nan" { return if raw[0] == '-' { -NAN } else { NAN }, true; }
    if raw[at..] == "inf" { return parse_flt(raw); }
    var p = decimal_digits(raw, at);
    if p < 0 || p == raw.len || (raw[at] == '0' && p > at+1) { return 0.0, false; }
    if raw[p] == '.' {
        p = decimal_digits(raw, p+1);
        if p < 0 { return 0.0, false; }
    }
    if p < raw.len && (raw[p] == 'e' || raw[p] == 'E') {
        p += 1;
        if p < raw.len && (raw[p] == '+' || raw[p] == '-') { p += 1; }
        p = decimal_digits(raw, p);
    }
    if p != raw.len { return 0.0, false; }
    var number: u8[>..] = [];
    if contains(raw, '_') {
        for c in raw { if c != '_' { number.push(c); } }
    }
    let f, ok = parse_flt(if number.len == 0 { raw } else { number[..] });
    return f, ok && is_finite(f);
}

fn two_digits(s: const u8[:], at: i64, maximum: i64) -> i64 {
    if at+2 > s.len || !ascii::is_digit(s[at]) || !ascii::is_digit(s[at+1]) { return -1; }
    let n: i64 = 10*(s[at]-'0') + (s[at+1]-'0');
    return if n <= maximum { n } else { -1 };
}

fn month_days(year: const u8[:], month: const u8[:]) -> i64 {
    let high = two_digits(year, 0, 99);
    let low = two_digits(year, 2, 99);
    let leap = low%4 == 0 && (low != 0 || high%4 == 0);
    let days = [31, if leap { 29 } else { 28 }, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    days[two_digits(month, 0, 12)-1]
}

fn date_valid(raw: const u8[:]) -> bool {
    if raw.len < 10 || raw[4] != '-' || raw[7] != '-' { return false; }
    if two_digits(raw, 0, 99) < 0 || two_digits(raw, 2, 99) < 0 || two_digits(raw, 5, 12) < 1 { return false; }
    two_digits(raw, 8, month_days(raw[..4], raw[5..7])) > 0
}

// Conversion from toml::Value into a String uses the canonical datetime
// spelling. Seconds are optional and precision stops at nanoseconds.
fn datetime(raw: const u8[:], out: u8[>..]&) -> bool {
    if raw.len < 5 { return false; }
    let date = raw[4] == '-';
    var p = 0;
    if date {
        if !date_valid(raw) { return false; }
        out.append(raw[..10]);
        if raw.len == 10 { return true; }
        if raw[10] != 'T' && raw[10] != 't' && raw[10] != ' ' { return false; }
        out.push('T');
        p = 11;
    }
    if raw.len < p+5 || raw[p+2] != ':' ||
       two_digits(raw, p, 23) < 0 || two_digits(raw, p+3, 59) < 0 { return false; }
    out.append(raw[p..p+5]);
    p += 5;
    if p < raw.len && raw[p] == ':' {
        if two_digits(raw, p+1, 60) < 0 { return false; }
        out.append(raw[p..p+3]);
        p += 3;
        if p < raw.len && raw[p] == '.' {
            let at = p;
            p += 1;
            while p < raw.len && ascii::is_digit(raw[p]) { p += 1; }
            if p == at+1 { return false; }
            var end = min(p, at+10);
            while end > at+2 && raw[end-1] == '0' { end -= 1; }
            out.append(raw[at..end]);
        }
    }
    if p == raw.len { return true; }
    if !date { return false; }
    if raw[p..] == "z" || raw[p..] == "Z" { out.push('Z'); return true; }
    if p+6 != raw.len || (raw[p] != '-' && raw[p] != '+') || raw[p+3] != ':' ||
       two_digits(raw, p+1, 23) < 0 || two_digits(raw, p+4, 59) < 0 { return false; }
    if raw[p..] == "-00:00" { out.append("+00:00"); }
    else { out.append(raw[p..]); }
    true
}
