// Port of helix-core/src/movement.rs. Signed distances combine direction
// and count. Word motions preserve Helix's distinction between the range
// being selected and the block cursor at that range's head.
namespace hx;

import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.position;
import core.selection;

fn move_horizontally(text: const u8[:], r: Range, delta: i64, extend: bool) -> Range {
    let pos = offset_graphemes(text, cursor(text, r), delta);
    return put_cursor(text, r, pos, extend);
}

// Relative motion visits only the traversed lines. An unterminated last
// line is still a full line, not a way to move to an imaginary next row.
fn offset_lines(text: const u8[:], pos: i64, delta: i64) -> i64 {
    var start = line_start(text, pos);
    var n = delta;
    while n > 0 && start < text.len {
        let following = next_line(text, start);
        if following == text.len && text[following - 1] != '\n' { break; }
        start = following;
        n -= 1;
    }
    while n < 0 && start > 0 {
        start = line_start(text, start - 1);
        n += 1;
    }
    return start;
}

fn move_vertically(text: const u8[:], r: Range, delta: i64, extend: bool, tab_width: i64,
                   revision: i64 = -1) -> Range {
    let pos = cursor(text, r);
    let col = if r.old_col < 0 { visual_col(text,pos,tab_width,revision) } else { r.old_col };
    let start = if lines_indexed(text.len,revision) {
        line_pos(text,clamp(line_number(text,pos,revision)+delta,0,line_count(text,revision)-1),revision)
    } else { offset_lines(text, pos, delta) };
    if extend && start == text.len { return r; }
    var result = put_cursor(text, r, pos_at_visual_col(text,start,col,tab_width,revision), extend);
    result.old_col = col;
    return result;
}

const WORD = 0;
const LONG_WORD = 1;
const SUB_WORD = 2;

fn is_word_boundary(a: i64, b: i64, forward: bool, kind: i64) -> bool {
    let before = categorize_char(a);
    let after = categorize_char(b);
    if kind == LONG_WORD {
        if (before == CharCategory.Word && after == CharCategory.Punctuation) ||
           (before == CharCategory.Punctuation && after == CharCategory.Word) { return false; }
    } else if kind == SUB_WORD && before == CharCategory.Word && after == CharCategory.Word {
        if (a == '_') != (b == '_') { return true; }
        if forward { return char_is_lowercase(a) && char_is_uppercase(b); }
        return char_is_uppercase(a) && char_is_lowercase(b);
    }
    return before != after;
}

fn reached_target(a: i64, b: i64, forward: bool, to_end: bool, kind: i64) -> bool {
    if !is_word_boundary(a, b, forward, kind) { return false; }
    if char_is_line_ending(b) { return true; }
    let ch = if forward != to_end { b } else { a };
    return !char_is_space(ch) && !(kind == SUB_WORD && ch == '_');
}

fn range_to_target(text: const u8[:], origin: Range, forward: bool, to_end: bool, kind: i64) -> Range {
    var anchor = origin.anchor;
    var head = origin.head;
    var previous = if forward { char_before(text, head) } else { char_at(text, head) };
    // Only advance the anchor when starting right on a boundary, or when
    // skipping one or more line breaks at the start of a motion.
    while true {
        let ch = if forward { char_at(text, head) } else { char_before(text, head) };
        if !char_is_line_ending(ch) { break; }
        previous = ch;
        head = if forward { next_char(text, head) } else { prev_char(text, head) };
    }
    if char_is_line_ending(previous) { anchor = head; }

    let start = head;
    while true {
        let ch = if forward { char_at(text, head) } else { char_before(text, head) };
        if ch < 0 { break; }
        if previous < 0 || reached_target(previous, ch, forward, to_end, kind) {
            if head != start { break; }
            anchor = head;
        }
        previous = ch;
        head = if forward { next_char(text, head) } else { prev_char(text, head) };
    }
    return range(anchor, head);
}

fn move_word(text: const u8[:], r: Range, count: i64, forward: bool, to_end: bool,
             kind: i64, extend: bool) -> Range {
    if (forward && r.head >= text.len) || (!forward && r.head <= 0) { return r; }
    let pos = cursor(text, r);
    var result = with_direction(range(pos, next_grapheme(text, pos)), forward);
    for _ in count {
        let next = range_to_target(text, result, forward, to_end, kind);
        if result == next { break; }
        result = next;
    }
    if extend { return put_cursor(text, r, cursor(text, result), true); }
    return result;
}

// Paragraphs are separated by empty lines. Lines containing only spaces
// still belong to their paragraph.
fn empty_line(text: const u8[:], start: i64) -> bool {
    return start >= text.len || text[start] == '\n' ||
           (text[start] == '\r' && start + 1 < text.len && text[start + 1] == '\n');
}

fn paragraph_backward(text: const u8[:], start: i64) -> i64 {
    var p = start;
    var in_body = false;
    while p > 0 {
        let prior = line_start(text, p - 1);
        if empty_line(text, prior) {
            if in_body { break; }
        } else { in_body = true; }
        p = prior;
    }
    return p;
}

fn paragraph_forward(text: const u8[:], start: i64) -> i64 {
    var p = start;
    while p < text.len && !empty_line(text, p) { p = next_line(text, p); }
    while p < text.len && empty_line(text, p) { p = next_line(text, p); }
    return p;
}

fn move_paragraph(text: const u8[:], r: Range, delta: i64, extend: bool) -> Range {
    let pos = cursor(text, r);
    var start = line_start(text, pos);
    var anchor = r.head;
    var n = delta;
    if n < 0 {
        let boundary = empty_line(text, prev_line(text, start)) && !empty_line(text, start);
        if boundary && pos != start { start = next_line(text, start); }
        if boundary && pos == start { anchor = pos; }
        while n < 0 && start > 0 {
            start = paragraph_backward(text, start);
            n += 1;
        }
    } else {
        let following = next_line(text, start);
        let boundary = empty_line(text, start) && !empty_line(text, following);
        if boundary && pos == prev_grapheme(text, following) { start = following; }
        else { anchor = pos; }
        while n > 0 && start < text.len {
            start = paragraph_forward(text, start);
            n -= 1;
        }
    }
    if extend { anchor = put_cursor(text, r, start, true).anchor; }
    return range(anchor, start);
}

// helix-term/src/commands.rs::jump_to_word tests both graphemes under a
// prospective label. A punctuation run is a word for e and b but cannot
// receive a label. A decomposed grapheme can also contain non-word scalars.
fn jump_label_fits(text: const u8[:], at: i64, forward: bool) -> bool {
    var p = at;
    for _ in 2 {
        let q = if forward { prev_grapheme(text,p) } else { next_grapheme(text,p) };
        if p == q { return false; }
        var i = min(p,q);
        let stop = max(p,q);
        while i < stop {
            let ch,next = decode_char(text,i);
            if !char_is_word(ch) { return false; }
            i = next;
        }
        p = q;
    }
    return true;
}

fn jump_word_in(text: const u8[:], bound: i64, current: Range&, forward: bool) -> bool {
    while (forward && current.head < bound) || (!forward && current.head > bound) {
        let candidate = move_word(text,current,1,forward,forward,WORD,false);
        if (forward && candidate.head <= current.head) ||
           (!forward && candidate.head >= current.head) { break; }
        current = candidate;
        if !jump_label_fits(text,current.head,forward) { continue; }
        if forward {
            while current.anchor < text.len && !char_is_word(char_at(text,current.anchor)) {
                current.anchor = next_char(text,current.anchor);
            }
        } else {
            while current.anchor > 0 && !char_is_word(char_before(text,current.anchor)) {
                current.anchor = prev_char(text,current.anchor);
            }
        }
        return true;
    }
    return false;
}

// Collect alternating forward/backward targets, preserving the direction
// for extend_to_word. Search from the cursor and stop once the last label
// is assigned, even if a single visible line contains millions of words.
fn jump_words(text: const u8[:], start: i64, end: i64, pos: i64, limit: i64, words: Range[>..]&) {
    words.clear();
    if limit <= 0 { return; }
    var ahead = point(pos);
    var behind = point(pos);
    if pos < text.len && !char_is_space(char_at(text,pos)) {
        let right = move_word(text,ahead,1,true,true,WORD,false);
        if right.anchor == pos { ahead = right; }
        let left = move_word(text,behind,1,false,false,WORD,false);
        if left.anchor == next_grapheme(text,pos) { behind = left; }
    }
    while words.len < limit {
        let n = words.len;
        if jump_word_in(text,end,ahead,true) {
            words.push(ahead);
            if words.len == limit { return; }
        }
        if jump_word_in(text,start,behind,false) { words.push(behind); }
        if n == words.len { break; }
    }
}
