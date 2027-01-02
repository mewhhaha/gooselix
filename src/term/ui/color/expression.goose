// Relative color arithmetic follows csscolorparser 0.8.4 (MIT). Each
// calc() contains one binary operation. Nested operations use parentheses.
namespace css;
import std;
import math;
import term.ui.color.channels;

const MAX_DEPTH = 32;

fn space(s: const u8[:], at: i64&) -> bool {
    let start = at;
    while at < s.len && s[at] == ' ' { at += 1; }
    return start != at;
}

fn decimal(s: const u8[:]) -> f32, bool {
    let raw, ok = parse_flt(s);
    let value = raw as f32;
    return value, ok && is_finite(value);
}

fn channel_names(mode: Model) -> const u8[:] {
    if mode == Model.Rgb { return "rgb"; }
    if mode == Model.Hsl { return "hsl"; }
    if mode == Model.Hsv { return "hsv"; }
    if mode == Model.Hwb { return "hwb"; }
    if mode == Model.Lab || mode == Model.Oklab { return "lab"; }
    "lch"
}

fn scalar(s: const u8[:], names: const u8[:], vars: const f32[4]&) -> f32, bool {
    if s == "alpha" { return vars[3], true; }
    if s.len == 1 {
        for key, i in names {
            if s[0] == key { return vars[i], true; }
        }
    }
    decimal(s)
}

fn arithmetic(c: u8) -> bool { c == '+' || c == '-' || c == '*' || c == '/' }

fn operand(s: const u8[:], at: i64&) -> const u8[:] {
    let _ = space(s, at);
    let start = at;
    if at < s.len && s[at] == '-' { at += 1; }
    var nesting = 0;
    while at < s.len {
        let c = s[at];
        if nesting == 0 && (c == ' ' || arithmetic(c)) { break; }
        if c == '(' { nesting += 1; }
        else if c == ')' { nesting = max(0, nesting-1); }
        at += 1;
    }
    return s[start..at];
}

recursive fn calc(s: const u8[:], names: const u8[:], vars: const f32[4]&, depth: i64) -> f32, bool {
    if s.len == 0 { return 0.0, false; }
    if s[0] != '(' { return scalar(s, names, vars); }
    if depth > MAX_DEPTH || s[s.len-1] != ')' { return 0.0, false; }
    let body = s[1..s.len-1];
    var at = 0;
    let left = operand(body, at);
    let _ = space(body, at);
    if at == body.len || !arithmetic(body[at]) { return 0.0, false; }
    let op = body[at];
    at += 1;
    let right = operand(body, at);
    let _ = space(body, at);
    if at != body.len { return 0.0, false; }
    let x, ok = calc(left, names, vars, depth+1);
    if !ok { return 0.0, false; }
    let y, valid = calc(right, names, vars, depth+1);
    if !valid { return 0.0, false; }
    if op == '+' { return x+y, true; }
    if op == '-' { return x-y, true; }
    if op == '*' { return x*y, true; }
    if y == 0.0 { return 0.0, false; }
    return x/y, true;
}

fn evaluate(s: const u8[:], names: const u8[:], vars: const f32[4]&) -> f32, bool {
    if starts_with(s, "calc(") { return calc(s[4..], names, vars, 0); }
    scalar(s, names, vars)
}
