// Port of the delimiter table and plain-text path of
// helix-core/src/match_brackets.rs. Structural queries live in core.object.
namespace hx;

import std;
import core.chars;
import core.selection;

const MAX_PLAINTEXT_SCAN = 10000;

const OPEN_BRACKETS: i64[9] = ['(', '[', '{', '<', 0x2018, 0x201c, 0x00ab, 0x300c, 0xff08];
const CLOSE_BRACKETS: i64[9] = [')', ']', '}', '>', 0x2019, 0x201d, 0x00bb, 0x300d, 0xff09];

fn bracket_index(ch: i64) -> i64 {
    if ch == '(' || ch == ')' { return 0; }
    if ch == '[' || ch == ']' { return 1; }
    if ch == '{' || ch == '}' { return 2; }
    if ch == '<' || ch == '>' { return 3; }
    if ch < 128 { return -1; }
    if ch == 0x2018 || ch == 0x2019 { return 4; }
    if ch == 0x201c || ch == 0x201d { return 5; }
    if ch == 0x00ab || ch == 0x00bb { return 6; }
    if ch == 0x300c || ch == 0x300d { return 7; }
    if ch == 0xff08 || ch == 0xff09 { return 8; }
    return -1;
}

fn get_pair(ch: i64) -> i64, i64 {
    let i = bracket_index(ch);
    if i < 0 { return ch, ch; }
    return OPEN_BRACKETS[i], CLOSE_BRACKETS[i];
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

struct BracketCursor {
    index: i64,
    pos: i64,
    depth: i64 = 0,
    step: i64 = 0,
    previous: i64 = -1,
}

// Each delimiter type has its own nesting depth. Link only watched
// openings at that depth, so unwatched brackets take constant space.
// Reversing the traversal gives the corresponding search from a closer.
fn match_bracket_run(text: const u8[:], ranges: Range[:], requests: BracketCursor[:],
                     forward: bool, extend: bool) {
    var top = [-1;9];
    var levels = [0;9];
    var active = 0;
    var at = 0;
    var step = 0;
    var latest = 0;
    var next = 0;
    loop {
        if active == 0 || step-latest > MAX_PLAINTEXT_SCAN {
            if next == requests.len { break; }
            active = 0;
            top = [-1;9];
            levels = [0;9];
            at = requests[next].pos;
        }
        let ch = char_at(text, at);
        let kind = bracket_index(ch);
        if kind >= 0 {
            if (ch == OPEN_BRACKETS[kind]) == forward {
                levels[kind] += 1;
                while next < requests.len && requests[next].pos == at {
                    requests[next].previous = top[kind];
                    requests[next].depth = levels[kind];
                    requests[next].step = step;
                    top[kind] = next;
                    active += 1;
                    latest = step;
                    next += 1;
                }
            } else {
                while top[kind] >= 0 && requests[top[kind]].depth == levels[kind] {
                    let request = requests[top[kind]];
                    if step-request.step <= MAX_PLAINTEXT_SCAN {
                        let r = ranges[request.index];
                        ranges[request.index] = put_cursor(text, r, at, extend);
                    }
                    active -= 1;
                    top[kind] = request.previous;
                }
                levels[kind] -= 1;
            }
        }
        if forward {
            at = next_char(text, at);
            if at >= text.len { break; }
        } else {
            if at == 0 { break; }
            at = prev_char(text, at);
        }
        step += 1;
    }
}

fn match_brackets_plaintext(text: const u8[:], ranges: Range[:], extend: bool) {
    if ranges.len == 1 {
        let r = ranges[0];
        let dest = find_matching_bracket_plaintext(text, cursor(text, r));
        if dest >= 0 { ranges[0] = put_cursor(text, r, dest, extend); }
        return;
    }
    var forward: BracketCursor[>..] = [];
    var backward: BracketCursor[>..] = [];
    for r, i in ranges {
        let pos = cursor(text, r, true);
        let ch = char_at(text, pos);
        let kind = bracket_index(ch);
        if kind < 0 { continue; }
        let request = BracketCursor { index: i, pos: pos, .. };
        if ch == OPEN_BRACKETS[kind] { forward.push(request); } else { backward.push(request); }
    }
    reverse(backward);
    match_bracket_run(text, ranges, forward, true, extend);
    match_bracket_run(text, ranges, backward, false, extend);
}
