// Faults in unquoted TOML scalars, from decoder/scalar.rs in toml_parser
// 1.1.2 (MIT, see LICENSE-toml_parser). A misspelled number is explained
// as a number. Anything else that is unquoted should have been a string.
namespace toml;
import std;
import loader.toml;
import loader.toml_scalar;
import loader.toml_datetime;
import loader.toml_grammar;

fn unquoted_text(raw: const u8[:], at: i64, g: Grammar&) {
    for quote in ["'''", "\"\"\"", "'", "\""] {
        if ends_with(raw, quote) {
            var expected: u8[..16] = "";
            format(expected, "\x60", quote, "\x60");
            late(g, "missing opening quote", expected, at, at);
            return;
        }
    }
    late(g, "string values must be quoted", "literal string", at, at+raw.len);
}

fn check_symbol(raw: const u8[:], at: i64, first: i64, g: Grammar&) {
    let c = raw[first] | 32;
    let word = if c == 't' { "true" } else if c == 'f' { "false" } else if c == 'i' { "inf" } else { "nan" };
    if raw[first..] == word { return; }
    if contains(raw, ' ') { unquoted_text(raw, at, g); return; }
    var expected: u8[..16] = "";
    format(expected, "\x60", word, "\x60");
    late(g, if c == 't' || c == 'f' { "invalid boolean" } else { "invalid float" }, expected, at+first, at+raw.len);
}

// Digits and separators of one part of a float. Return the end.
fn check_digits(raw: const u8[:], at: i64, start: i64, zeros: bool, name: const u8[:], g: Grammar&) -> i64 {
    var p = start;
    var count = 0;
    while p < raw.len && (raw[p] == '_' || ascii::is_digit(raw[p])) {
        if raw[p] != '_' { count += 1; }
        p += 1;
    }
    if count == 0 { late(g, name, "digits", at+start, at+start); }
    else if count > 1 && !zeros && raw[start] == '0' {
        late(g, "unexpected leading zero", "nothing", at+start, at+start+1);
    }
    p
}

fn check_float(raw: const u8[:], at: i64, start: i64, g: Grammar&) {
    var p = check_digits(raw, at, start, false, "invalid mantissa", g);
    if p < raw.len && raw[p] == '.' { p = check_digits(raw, at, p+1, true, "invalid fraction", g); }
    if p < raw.len && (raw[p] == 'e' || raw[p] == 'E') {
        p += 1;
        if p < raw.len && (raw[p] == '+' || raw[p] == '-') { p += 1; }
        p = check_digits(raw, at, p, true, "invalid exponent", g);
    }
    if p < raw.len { late(g, "invalid float", "nothing", at+p, at+raw.len); }
}

fn check_separators(raw: const u8[:], at: i64, start: i64, base: i64, g: Grammar&) {
    for i in start..raw.len {
        if raw[i] != '_' { continue; }
        let before = i > start && (raw[i-1] == '_' || parse_digit(raw[i-1], base) >= 0);
        let after = i+1 < raw.len && parse_digit(raw[i+1], base) >= 0;
        if !before || !after { late(g, "\x60_\x60 may only go between digits", "nothing", at+i, at+i+1); return; }
    }
}

// Write any run of digits as a decimal number of at most 40 digits.
fn decimal(digits: const u8[:], base: i64, out: u8[..40]&) -> bool {
    var reversed: u8[..40] = "0";
    for c in digits {
        if c == '_' { continue; }
        var carry = parse_digit(c, base);
        for &digit in reversed {
            let n = ((digit-'0') as i64)*base+carry;
            digit = (n%10) as! u8+'0';
            carry = n/10;
        }
        while carry > 0 {
            if reversed.len == reversed.cap { return false; }
            reversed.push((carry%10) as! u8+'0');
            carry /= 10;
        }
    }
    for i in reversed.len { out.push(reversed[reversed.len-1-i]); }
    true
}

fn above(digits: const u8[:], limit: const u8[:]) -> bool {
    digits.len > limit.len || (digits.len == limit.len && compare(digits, limit) > 0)
}

// The decoder tries u64, i128 and u128 before it gives up. A toml::Value
// holds none of them and words each refusal differently.
fn check_range(raw: const u8[:], at: i64, g: Grammar&) {
    let _, ok = integer(raw);
    if ok { return; }
    let minus = raw[0] == '-';
    let digits = raw[if minus || raw[0] == '+' { 1 } else { 0 }..];
    let letter = if digits.len > 1 { digits[1] } else { '0' };
    let base = if letter == 'x' { 16 } else if letter == 'o' { 8 } else if letter == 'b' { 2 } else { 10 };
    var number: u8[..40] = "";
    let counted = if base == 10 { digits } else { digits[2..] };
    let fits = counted.len > 0 && decimal(counted, base, number);
    let limit = if minus { "170141183460469231731687303715884105728" } else { "340282366920938463463374607431768211455" };
    var message: u8[..128] = "integer number overflowed";
    if !minus && fits && !above(number, "18446744073709551615") { message = "u64 value was too large"; }
    else if fits && !above(number, limit) {
        let wide = !minus && above(number, "170141183460469231731687303715884105727");
        message.clear();
        format(message, "invalid type: integer \x60", if minus { "-" } else { "" }, number,
               if wide { "\x60 as u128" } else { "\x60 as i128" }, ", expected any valid TOML value");
    }
    late(g, message, "", at, at+raw.len);
}

fn check_radix(raw: const u8[:], at: i64, start: i64, g: Grammar&) {
    let letter = raw[start+1];
    let c = letter | 32;
    if start > 0 { late(g, "integers with a radix cannot be signed", "nothing", at, at+1); }
    if c == 'd' { late(g, "redundant integer number prefix", "nothing", at, at+2); }
    else if letter != c {
        var expected: u8[..8] = "\x600";
        format(expected, [c], "\x60");
        late(g, "radix must be lowercase", expected, at+start, at+start+2);
    }
    let base = if c == 'x' { 16 } else if c == 'o' { 8 } else if c == 'b' { 2 } else { 10 };
    let name = if c == 'x' { "invalid hexadecimal number" } else if c == 'o' { "invalid octal number" }
               else if c == 'b' { "invalid binary number" } else { "invalid integer number" };
    let first = start+2;
    if first < raw.len && (raw[first] == '+' || raw[first] == '-') {
        late(g, "unexpected sign", "nothing", at+first, at+first+1);
    }
    for i in first..raw.len {
        if raw[i] != '_' && parse_digit(raw[i], base) < 0 { late(g, name, "", at+i, at+i); }
    }
    check_separators(raw, at, first, 16, g);
    check_range(raw, at, g);
}

fn check_number(raw: const u8[:], at: i64, start: i64, g: Grammar&) {
    var p = start;
    while p < raw.len && ascii::is_digit(raw[p]) { p += 1; }
    let rest = raw[p..];
    if starts_with(rest, "-") || starts_with(rest, ":") {
        let moment = inspect_datetime(raw);
        var message: u8[..32] = "invalid ";
        message.append(moment.what);
        if moment.invalid { late(g, message, moment.expected, at, at+raw.len); }
    } else if contains(rest, ' ') { unquoted_text(raw, at, g); }
    else if contains(rest, '.') || contains(rest, 'e') || contains(rest, 'E') {
        check_float(raw, at, start, g);
        check_separators(raw, at, start, 10, g);
        let _, finite = float_value(raw);
        if !finite { late(g, "floating-point number overflowed", "", at, at+raw.len); }
    } else if rest.len == 0 || rest[0] == '_' {
        if raw[start] == '0' && raw.len > start+1 { late(g, "unexpected leading zero", "nothing", at+start, at+start+1); }
        check_separators(raw, at, start, 16, g);
        check_range(raw, at, g);
    } else { unquoted_text(raw, at, g); }
}

fn check_unquoted(raw: const u8[:], at: i64, g: Grammar&) {
    if raw.len == 0 || (!ascii::is_digit(raw[0]) && contains(raw, ' ')) { unquoted_text(raw, at, g); return; }
    let signed = raw[0] == '+' || raw[0] == '-';
    let p = if signed { 1 } else { 0 };
    if p < raw.len && signed && (raw[p] == '+' || raw[p] == '-') {
        late(g, "redundant numeric sign", "nothing", at+p, at+p+1);
        return;
    }
    let c = if p < raw.len { raw[p] } else { 0 };
    if c == '.' { check_float(raw, at, 0, g); }
    else if c == '0' && p+1 < raw.len && contains("xXoObBdD", raw[p+1]) {
        if contains(raw, ' ') { unquoted_text(raw, at, g); }
        else { check_radix(raw, at, p, g); }
    } else if ascii::is_digit(c) || c == '_' { check_number(raw, at, p, g); }
    else if contains("iInN", c) || (!signed && contains("tTfF", c)) { check_symbol(raw, at, p, g); }
    else { unquoted_text(raw, at, g); }
}
