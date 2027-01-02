// What is wrong with a date or time, from FromStr for Datetime in
// toml_datetime 1.1.1 (MIT, see LICENSE-toml_parser). The checks run in the
// same order and only the first fault counts.
namespace toml;
import std;
import loader.toml_scalar;

struct Moment {
    raw: const u8[:],
    at: i64 = 0,
    what: const u8[:] = "datetime",
    invalid: bool = false,
    expected: u8[..64] = "",
}

fn reject(m: Moment&, expected: const u8[:]) {
    if m.invalid { return; }
    m.invalid = true;
    m.expected.append(expected);
}

fn upcoming(m: const Moment&) -> u8 {
    if m.at >= m.raw.len { return 0; }
    let c = m.raw[m.at];
    if c == 't' || c == 'z' { c-32 } else { c }
}

fn digits(m: Moment&, name: const u8[:]) -> const u8[:] {
    let start = m.at;
    while ascii::is_digit(upcoming(m)) { m.at += 1; }
    if m.at == start { reject(m, name); }
    m.raw[start..m.at]
}

fn separator(m: Moment&, c: u8, name: const u8[:]) {
    if upcoming(m) == c { m.at += 1; } else { reject(m, name); }
}

fn width(m: Moment&, part: const u8[:], size: i64, name: const u8[:]) {
    if part.len != size { reject(m, name); }
}

fn between(m: Moment&, part: const u8[:], low: i64, high: i64, name: const u8[:]) {
    if m.invalid { return; }
    let n, _ = parse_int(part, 10);
    if n >= low && n <= high { return; }
    reject(m, name);
    format(m.expected, " between ", if low == 0 { "00" } else { "01" }, " and ", high);
}

fn check_day(m: Moment&, year: const u8[:]) {
    m.what = "date";
    m.at += 1;
    let month = digits(m, "month");
    separator(m, '-', "\x60-\x60 (MM-DD)");
    let day = digits(m, "day");
    width(m, year, 4, "a four-digit year (YYYY)");
    width(m, month, 2, "a two-digit month (MM)");
    width(m, day, 2, "a two-digit day (DD)");
    between(m, month, 1, 12, "month");
    if !m.invalid { between(m, day, 1, month_days(year, month), "day"); }
}

fn check_clock(m: Moment&) {
    m.what = "time";
    let hour = digits(m, "hour");
    separator(m, ':', "\x60:\x60 (HH:MM)");
    let minute = digits(m, "minute");
    let precise = upcoming(m) == ':';
    if precise { m.at += 1; }
    let second = if precise { digits(m, "second") } else { "00" };
    if precise && upcoming(m) == '.' { m.at += 1; let _ = digits(m, "nanosecond"); }
    width(m, hour, 2, "a two-digit hour (HH)");
    width(m, minute, 2, "a two-digit minute (MM)");
    width(m, second, 2, "a two-digit second (SS)");
    between(m, hour, 0, 23, "hour");
    between(m, minute, 0, 59, "minute");
    between(m, second, 0, 60, "second");
}

fn check_offset(m: Moment&) {
    m.what = "offset";
    let sign = upcoming(m);
    if sign == 0 { return; }
    if sign != 'Z' && sign != '+' && sign != '-' { reject(m, "\x60Z\x60, +OFFSET, -OFFSET"); }
    m.at += 1;
    if sign == 'Z' { return; }
    let hour = digits(m, "hour");
    separator(m, ':', "\x60:\x60 (HH:MM)");
    let minute = digits(m, "minute");
    width(m, hour, 2, "a two-digit hour (HH)");
    width(m, minute, 2, "a two-digit minute (MM)");
    between(m, hour, 0, 23, "hours");
    between(m, minute, 0, 59, "minutes");
}

fn inspect_datetime(raw: const u8[:]) -> Moment {
    var m = Moment { raw: raw, .. };
    let first = digits(m, "year or hour");
    if upcoming(m) == ':' { m.at = 0; check_clock(m); }
    else if upcoming(m) != '-' { reject(m, "\x60-\x60 (YYYY-MM) or \x60:\x60 (HH:MM)"); }
    else {
        check_day(m, first);
        if !m.invalid { m.what = "date-time"; }
        let delimiter = upcoming(m);
        if delimiter != 0 {
            if delimiter != 'T' && delimiter != ' ' { reject(m, "\x60T\x60 between date and time"); }
            m.at += 1;
            if !m.invalid { check_clock(m); }
            if !m.invalid { check_offset(m); }
        }
    }
    if !m.invalid && m.at < raw.len { m.what = "datetime"; m.invalid = true; }
    m
}
