// Port of the delimiter table and plain-text path of
// helix-core/src/match_brackets.rs. Structural queries live in core.object.
namespace hx;

import core.chars;

const MAX_PLAINTEXT_SCAN = 10000;

fn get_pair(ch: i64) -> i64, i64 {
    if ch == '(' || ch == ')' { return '(', ')'; }
    if ch == '[' || ch == ']' { return '[', ']'; }
    if ch == '{' || ch == '}' { return '{', '}'; }
    if ch == '<' || ch == '>' { return '<', '>'; }
    if ch == 0x2018 || ch == 0x2019 { return 0x2018, 0x2019; }
    if ch == 0x201C || ch == 0x201D { return 0x201C, 0x201D; }
    if ch == 0x00AB || ch == 0x00BB { return 0x00AB, 0x00BB; }
    if ch == 0x300C || ch == 0x300D { return 0x300C, 0x300D; }
    if ch == 0xFF08 || ch == 0xFF09 { return 0xFF08, 0xFF09; }
    return ch, ch;
}

fn is_open_bracket(ch: i64) -> bool {
    let a, b = get_pair(ch);
    return a != b && ch == a;
}

fn is_close_bracket(ch: i64) -> bool {
    let a, b = get_pair(ch);
    return a != b && ch == b;
}

fn is_valid_bracket(ch: i64) -> bool {
    let a, b = get_pair(ch);
    return a != b;
}

fn is_symmetric_pair(ch: i64) -> bool {
    ch == '"' || ch == '\'' || ch == 96 || ch == '|'
}

fn is_open_pair(ch: i64) -> bool { is_open_bracket(ch) || is_symmetric_pair(ch) }
fn is_close_pair(ch: i64) -> bool { is_close_bracket(ch) || is_symmetric_pair(ch) }
fn is_valid_pair(ch: i64) -> bool { is_valid_bracket(ch) || is_symmetric_pair(ch) }

fn find_matching_bracket_plaintext(text: const u8[:], pos: i64) -> i64 {
    let ch = char_at(text, pos);
    let open, close = get_pair(ch);
    if open == close { return -1; }
    let forward = ch == open;
    let other = if forward { close } else { open };
    var p = pos;
    var depth = 1;
    for _ in MAX_PLAINTEXT_SCAN {
        if !forward && p == 0 { break; }
        p = if forward { next_char(text, p) } else { prev_char(text, p) };
        if p >= text.len { break; }
        let c = char_at(text, p);
        if c == ch { depth += 1; }
        else if c == other {
            depth -= 1;
            if depth == 0 { return p; }
        }
    }
    return -1;
}
