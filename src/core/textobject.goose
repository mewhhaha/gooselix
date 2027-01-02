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

fn inner_word(text: const u8[:], pos: i64, long: bool) -> Range {
    let a = find_word_boundary(text, pos, false, long);
    var b = pos;
    if pos < text.len && !char_is_space(char_at(text, pos)) {
        b = find_word_boundary(text, next_char(text, pos), true, long);
    }
    return range(a, b);
}

fn around_word(text: const u8[:], inner: Range) -> Range {
    if inner.anchor == inner.head { return inner; }
    var a = inner.anchor;
    var b = inner.head;
    while b < text.len && char_is_whitespace(char_at(text, b)) { b = next_char(text, b); }
    if b == inner.head {
        while a > 0 && char_is_whitespace(char_before(text, a)) { a = prev_char(text, a); }
    }
    return range(a, b);
}

// Keep the word itself distinct from surrounding whitespace. A cursor
// inside that whitespace can select a different object.
fn textobject_words(text: const u8[:], ranges: Range[:], around: bool, long: bool, aligned: bool = true) {
    var inner = range(-1, -1);
    var outer = inner;
    for &r in ranges {
        let pos = cursor(text, r, aligned);
        if pos < inner.anchor || pos >= inner.head {
            inner = inner_word(text, pos, long);
            outer = if around { around_word(text, inner) } else { inner };
        }
        r = outer;
    }
}

fn textobject_word(text: const u8[:], r: Range, around: bool, long: bool) -> Range {
    var ranges = [r];
    textobject_words(text, ranges, around, long, false);
    return ranges[0];
}

// Walk the left and right boundaries separately. Their origins remain
// ordered even when Helix treats the LF before a paragraph as part of
// the following body. Selections in the same paragraph share both scans.
fn textobject_paragraphs(text: const u8[:], ranges: Range[:], around: bool, count: i64,
                         revision: i64 = -1, aligned: bool = true) {
    var left = MotionWindow { forward:false, to_end:false, kind:PARAGRAPH, .. };
    var right = MotionWindow { forward:true, to_end:false, kind:PARAGRAPH, .. };
    var line = LineCursor {};
    for i in ranges.len {
        let index = ranges.len-1-i;
        let pos = cursor(text, ranges[index], aligned);
        let _ = seek_line(text, line, pos, revision);
        let start = line.start;
        let following = min(text.len, line.lf+1);
        let empty = empty_line(text, start);
        let after = empty && !empty_line(text, following);
        var before = false;
        if !empty && start > 0 {
            var end = start-1;
            if end > 0 && text[end-1] == '\r' { end -= 1; }
            before = end == 0 || text[end-1] == '\n';
        }
        if after && pos == prev_grapheme(text, following) {
            ranges[index] = point(following);
        } else {
            let from = if before || after { following } else { start };
            let a = scan_motion(text, left, point(from), 1);
            ranges[index] = range(a.head, start);
        }
    }

    var previous = range(-1, -1);
    var trimmed = range(-1, -1);
    for &r in ranges {
        let start = r.head;
        let last = scan_motion(text, right, point(start), count);
        var done = right.seen;
        if empty_line(text, start) { done -= 1; }
        var a = r.anchor;
        var b = last.head;
        if done < count && b == text.len {
            if a != previous.anchor { previous = range(a, paragraph_backward(text, a)); }
            a = previous.head;
        }
        if !around {
            if trimmed.anchor != b {
                let untrimmed = b;
                while b > 0 {
                    let prev = line_start(text, b-1);
                    if !empty_line(text, prev) { break; }
                    b = prev;
                }
                trimmed = range(untrimmed, b);
            } else { b = trimmed.head; }
        }
        r = range(a, b);
    }
}

fn textobject_paragraph(text: const u8[:], r: Range, around: bool, count: i64) -> Range {
    var ranges = [r];
    textobject_paragraphs(text, ranges, around, count, -1, false);
    return ranges[0];
}

fn pair_range(text: const u8[:], r: Range, a: i64, b: i64, around: bool) -> Range {
    if a < 0 || b < 0 { return r; }
    let anchor = if r.head >= r.anchor { a } else { b };
    let head = if r.head >= r.anchor { b } else { a };
    // A mismatched closer at zero can identify both sides at the same
    // position. Helix compares the delimiters before extending one side.
    if (anchor < head) == around { return range(anchor, next_grapheme(text, head)); }
    return range(next_grapheme(text, anchor), head);
}

fn textobject_pair(text: const u8[:], r: Range, ch: i64, around: bool, count: i64) -> Range {
    let a, b = find_pairs(text, r, ch, count);
    return pair_range(text, r, a, b, around);
}

fn textobject_pairs(text: const u8[:], ranges: Range[:], ch: i64, around: bool, count: i64) {
    var pairs: Range[>..] = [];
    plain_pairs(text, ranges, ch, count, pairs);
    for pair, i in pairs {
        let r = ranges[i];
        ranges[i] = pair_range(text, r, pair.anchor, pair.head, around);
    }
}
