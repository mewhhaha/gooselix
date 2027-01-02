// Port of helix-core/src/increment/date_time.rs. The field letters below
// follow chrono's format specifiers. I is a non-padded twelve-hour clock.
namespace increment;

import std;

let FORMATS: const u8[:][16] = [
    "Y-m-d H:M:S", "Y/m/d H:M:S", "Y-m-d H:M", "Y/m/d H:M",
    "Y-m-d", "Y/m/d", "a b d Y", "d-b-Y", "Y b d", "b d, Y",
    "I:M:S P", "I:M P", "I:M:S p", "I:M p", "H:M:S", "H:M",
];
let MONTHS: const u8[:][12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];
let DAYS: const u8[:][7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

struct DateTime {
    year: i64 = 0,
    month: i64 = 0,
    day: i64 = 0,
    weekday: i64 = -1,
    hour: i64 = -1,
    minute: i64 = 0,
    second: i64 = 0,
}

fn floor_div(a: i64, b: i64) -> i64 {
    if a < 0 { (a - b + 1) / b } else { a / b }
}

// March starts each year of the 400-year cycle so the leap day is last.
// Return days since 1970-01-01. The inverse also validates month lengths.
fn days_from_date(t: DateTime) -> i64 {
    let y = if t.month <= 2 { t.year - 1 } else { t.year };
    let m = if t.month <= 2 { t.month + 9 } else { t.month - 3 };
    let era = floor_div(y, 400);
    let year = y - era * 400;
    let day = (153 * m + 2) / 5 + t.day - 1;
    return era * 146097 + year * 365 + year / 4 - year / 100 + day - 719468;
}

fn date_from_days(days: i64, t: DateTime&) {
    let era = floor_div(days + 719468, 146097);
    let d = days + 719468 - era * 146097;
    let year = (d - d / 1460 + d / 36524 - d / 146096) / 365;
    let day = d - (year * 365 + year / 4 - year / 100);
    let month = (5 * day + 2) / 153;
    t.day = day - (153 * month + 2) / 5 + 1;
    t.month = if month < 10 { month + 3 } else { month - 9 };
    t.year = era * 400 + year;
    if t.month <= 2 { t.year += 1; }
    t.weekday = ((days + 4) % 7 + 7) % 7;
}

fn decimal_field(text: const u8[:], pos: i64&, width: i64) -> i64 {
    if pos + width > text.len { return -1; }
    var n = 0;
    for _ in width {
        let c = text[pos];
        if c < '0' || c > '9' { return -1; }
        n = n * 10 + c - '0';
        pos += 1;
    }
    return n;
}

fn parse_date(text: const u8[:], fmt: const u8[:], t: DateTime&) -> bool {
    var p = 0;
    for c in fmt {
        if p >= text.len { return false; }
        if c == 'a' || c == 'b' {
            if p + 3 > text.len { return false; }
            let name = text[p..p + 3];
            if c == 'a' {
                for day, i in DAYS { if day == name { t.weekday = i; break; } }
                if t.weekday < 0 { return false; }
            } else {
                for month, i in MONTHS { if month == name { t.month = i + 1; break; } }
                if t.month == 0 { return false; }
            }
            p += 3;
        } else if c == 'P' || c == 'p' {
            if p + 2 > text.len { return false; }
            let suffix = text[p..p + 2];
            if t.hour == 12 { t.hour = 0; }
            if suffix == (if c == 'P' { "pm" } else { "PM" }) { t.hour += 12; }
            else if suffix != (if c == 'P' { "am" } else { "AM" }) { return false; }
            p += 2;
        } else if c == 'I' {
            let width = if text[p] == '1' && p + 1 < text.len && text[p + 1] != ':' { 2 } else { 1 };
            t.hour = decimal_field(text, p, width);
            if t.hour < 1 || t.hour > 12 { return false; }
        } else if c == 'Y' || c == 'm' || c == 'd' || c == 'H' || c == 'M' || c == 'S' {
            let value = decimal_field(text, p, if c == 'Y' { 4 } else { 2 });
            if value < 0 { return false; }
            if c == 'Y' { t.year = value; }
            if c == 'm' { t.month = value; if value < 1 || value > 12 { return false; } }
            if c == 'd' { t.day = value; if value < 1 || value > 31 { return false; } }
            if c == 'H' { t.hour = value; if value > 23 { return false; } }
            if c == 'M' { t.minute = value; if value > 59 { return false; } }
            if c == 'S' { t.second = value; if value > 59 { return false; } }
        } else {
            if text[p] != c { return false; }
            p += 1;
        }
    }
    return p == text.len;
}

fn zero_padded(out: u8[>..]&, value: i64, width: i64) {
    var divisor = 1;
    for _ in 1..width { divisor *= 10; }
    while divisor > value && divisor > 1 { out.push('0'); divisor /= 10; }
    format(out, value);
}

fn format_date(fmt: const u8[:], t: DateTime, out: u8[>..]&) {
    for c in fmt {
        if c == 'Y' {
            if t.year < 0 { out.push('-'); }
            else if t.year > 9999 { out.push('+'); }
            zero_padded(out, abs(t.year), 4);
        } else if c == 'm' { zero_padded(out, t.month, 2); }
        else if c == 'd' { zero_padded(out, t.day, 2); }
        else if c == 'H' { zero_padded(out, t.hour, 2); }
        else if c == 'M' { zero_padded(out, t.minute, 2); }
        else if c == 'S' { zero_padded(out, t.second, 2); }
        else if c == 'I' { format(out, (t.hour + 11) % 12 + 1); }
        else if c == 'a' { out.append(DAYS[t.weekday]); }
        else if c == 'b' { out.append(MONTHS[t.month - 1]); }
        else if c == 'p' { out.append(if t.hour < 12 { "AM" } else { "PM" }); }
        else if c == 'P' { out.append(if t.hour < 12 { "am" } else { "pm" }); }
        else { out.push(c); }
    }
}

fn date_time(text: const u8[:], amount: i64, out: u8[>..]&) -> bool {
    if text.len < 5 || text.len > 19 { return false; }
    for fmt in FORMATS {
        var t = DateTime {};
        if !parse_date(text, fmt, t) { continue; }
        var days = amount;
        if t.hour >= 0 {
            if amount < -153722867280912 || amount > 153722867280912 { return false; }
            let minutes = t.hour * 60 + t.minute + amount;
            days = floor_div(minutes, 1440);
            let time = minutes - days * 1440;
            t.hour = time / 60;
            t.minute = time % 60;
        }
        if t.month != 0 {
            if days < -100000000 || days > 100000000 { return false; }
            let serial = days_from_date(t);
            var check = DateTime {};
            date_from_days(serial, check);
            if check.month != t.month || check.day != t.day ||
               (t.weekday >= 0 && check.weekday != t.weekday) { continue; }
            date_from_days(serial + days, t);
            if t.year < -262143 || t.year > 262142 { return false; }
        }
        format_date(fmt, t, out);
        return true;
    }
    return false;
}
