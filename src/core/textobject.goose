// Port of helix-core/src/textobject.rs. Syntax-backed objects are handled
// by core.object. Plain word, paragraph and pair objects are independent.
namespace hx;

import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.movement;
import core.selection;
import core.surround;

fn find_word_boundary(text: const u8[:], start: i64, forward: bool, long: bool) -> i64 {
    var p = start;
    let prior = if forward { char_before(text, p) } else { char_at(text, p) };
    var category = if prior < 0 { CharCategory.Whitespace } else { categorize_char(prior) };
    while true {
        let c = if forward { char_at(text, p) } else { char_before(text, p) };
        if c < 0 || char_is_space(c) { break; }
        let next = categorize_char(c);
        if !long && next != category && p != 0 && p != text.len { break; }
        category = next;
        p = if forward { next_char(text, p) } else { prev_char(text, p) };
    }
    return p;
}

fn textobject_word(text: const u8[:], r: Range, around: bool, long: bool) -> Range {
    let pos = cursor(text, r);
    var a = find_word_boundary(text, pos, false, long);
    var b = pos;
    if pos < text.len && !char_is_space(char_at(text, pos)) {
        b = find_word_boundary(text, next_char(text, pos), true, long);
    }
    if !around || a == b { return range(a, b); }
    let end = b;
    while b < text.len && char_is_whitespace(char_at(text, b)) { b = next_char(text, b); }
    if b == end {
        while a > 0 && char_is_whitespace(char_before(text, a)) { a = prev_char(text, a); }
    }
    return range(a, b);
}

fn textobject_paragraph(text: const u8[:], r: Range, around: bool, count: i64) -> Range {
    let pos = cursor(text, r);
    var start = line_start(text, pos);
    let following = next_line(text, start);
    let before = empty_line(text, prev_line(text, start)) && !empty_line(text, start);
    let after = empty_line(text, start) && !empty_line(text, following);
    let boundary = after && pos == prev_grapheme(text, following);
    var a = if before || after { following } else { start };
    if boundary { start = following; } else { a = paragraph_backward(text, a); }

    var b = start;
    var done = 0;
    for _ in count {
        if b >= text.len { break; }
        if !empty_line(text, b) { done += 1; }
        b = paragraph_forward(text, b);
    }
    if done < count && b == text.len { a = paragraph_backward(text, a); }
    if !around {
        while b > 0 {
            let prev = line_start(text, b - 1);
            if !empty_line(text, prev) { break; }
            b = prev;
        }
    }
    return range(a, b);
}

fn pair_range(text: const u8[:], r: Range, a: i64, b: i64, around: bool) -> Range {
    if a < 0 || b < 0 { return r; }
    let start = if around { a } else { next_grapheme(text, a) };
    let end = if around { next_grapheme(text, b) } else { b };
    return with_direction(range(start, end), r.head >= r.anchor);
}

fn textobject_pair(text: const u8[:], r: Range, ch: i64, around: bool, count: i64) -> Range {
    let a, b = find_pairs(text, r, ch, count);
    return pair_range(text, r, a, b, around);
}
