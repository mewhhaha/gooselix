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

// Batched motions receive ordered, grapheme-aligned selections.
// If the previous motion crosses the new cursor, its destination is
// already partway through this motion. Advance by the number of graphemes
// between the two cursor positions. A clamped destination stays clamped.
fn move_ranges_horizontally(text: const u8[:], ranges: Range[:], delta: i64, extend: bool) {
    let forward = delta >= 0;
    let stop = if forward { text.len } else { 0 };
    var previous = -1;
    var dest = 0;
    for i in ranges.len {
        let index = if forward { i } else { ranges.len-1-i };
        let r = ranges[index];
        let pos = cursor(text,r,true);
        if previous >= 0 && ((forward && pos < dest) || (!forward && pos > dest)) {
            if dest != stop {
                var p = min(previous,pos);
                let end = max(previous,pos);
                var distance = 0;
                while p < end {
                    p = next_grapheme(text,p,true);
                    distance += 1;
                }
                dest = offset_graphemes(text,dest,if forward { distance } else { -distance },true);
            }
        } else { dest = offset_graphemes(text,pos,delta,true); }
        ranges[index] = put_cursor(text,r,dest,extend,true);
        previous = pos;
    }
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
                   revision: i64 = -1, aligned: bool = false) -> Range {
    let pos = cursor(text,r,aligned);
    let col = if r.old_col < 0 { visual_col(text,pos,tab_width,revision) } else { r.old_col };
    let start = if lines_indexed(text.len,revision) {
        line_pos(text,clamp(line_number(text,pos,revision)+delta,0,line_count(text,revision)-1),revision)
    } else { offset_lines(text, pos, delta) };
    if extend && start == text.len { return r; }
    var result = put_cursor(text, r, pos_at_visual_col(text,start,col,tab_width,revision),extend,aligned);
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
        if previous < 0 || (previous != ch && reached_target(previous, ch, forward, to_end, kind)) {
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
    let pos = cursor(text, r);
    if (forward && r.head >= text.len) || (!forward && r.head <= 0) {
        return if extend { put_cursor(text, r, pos, true) } else { r };
    }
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

// Cursors are ordered. Move both ends of a counted scan in the direction
// of travel, discarding boundaries passed by the next cursor. This needs
// only two ranges even when the count exceeds the size of the document.
const PARAGRAPH = 3;
struct MotionWindow {
    first: Range = Range {},
    last: Range = Range {},
    seen: i64 = 0,
    forward: bool,
    to_end: bool,
    kind: i64,
}

fn boundary_step(text: const u8[:], window: MotionWindow, head: i64) -> Range {
    if window.kind == PARAGRAPH {
        let next = if window.forward { paragraph_forward(text,head) } else { paragraph_backward(text,head) };
        return range(-1,next);
    }
    // A negative anchor means the cursor started inside a word. An
    // explicit anchor marks the boundary after any skipped line breaks.
    return range_to_target(text,range(-1,head),window.forward,window.to_end,window.kind);
}

fn scan_motion(text: const u8[:], w: MotionWindow&, origin: Range, count: i64) -> Range {
    if count <= 0 { return origin; }
    let head = origin.head;
    let stop = if w.forward { text.len } else { 0 };
    if w.seen == 0 || (w.forward && head >= w.last.head) || (!w.forward && head <= w.last.head) {
        w.first = boundary_step(text,w,head);
        w.last = w.first;
        w.seen = 1;
    } else {
        while w.seen > 1 && ((w.forward && head >= w.first.head) || (!w.forward && head <= w.first.head)) {
            w.seen -= 1;
            w.first = if w.seen == 1 { w.last } else { boundary_step(text,w,w.first.head) };
        }
    }
    while w.seen < count && w.last.head != stop {
        w.last = boundary_step(text,w,w.last.head);
        w.seen += 1;
    }
    let at_boundary = w.last.anchor >= 0 &&
                      ((w.forward && head <= w.last.anchor) || (!w.forward && head >= w.last.anchor));
    let anchor = if at_boundary { w.last.anchor } else { origin.anchor };
    return range(anchor,w.last.head);
}

fn move_words(text: const u8[:], ranges: Range[:], count: i64, forward: bool, to_end: bool,
              kind: i64, extend: bool) {
    var ends = GraphemeBoundaryCursor {};
    var window = MotionWindow { forward:forward, to_end:to_end, kind:kind, .. };
    for i in ranges.len {
        let index = if forward { i } else { ranges.len-1-i };
        let r = ranges[index];
        if (forward && r.head >= text.len) || (!forward && r.head <= 0) {
            // Extending still places the cursor, which drops its column.
            if extend { ranges[index] = put_cursor(text,r,cursor(text,r,true),true,true); }
            continue;
        }
        let pos = cursor(text,r,true);
        let start = with_direction(range(pos,next_grapheme(text,pos,true)),forward);
        let next = scan_motion(text,window,start,count);
        if extend {
            let at = if next.head > next.anchor { boundary_previous(text,ends,next.head) }
                     else { next.head };
            ranges[index] = put_cursor(text,r,at,true,true);
        } else { ranges[index] = next; }
    }
}

fn move_paragraphs(text: const u8[:], ranges: Range[:], delta: i64, extend: bool,
                   revision: i64 = -1, aligned: bool = true) {
    var window = MotionWindow { forward:delta >= 0, to_end:false, kind:PARAGRAPH, .. };
    var line = LineCursor {};
    for i in ranges.len {
        let index = if delta >= 0 { i } else { ranges.len-1-i };
        let r = ranges[index];
        let pos = cursor(text,r,aligned);
        let _ = seek_line(text,line,pos,revision);
        var start = line.start;
        let following = min(text.len,line.lf+1);
        var anchor = r.head;
        if delta < 0 {
            // Only the two bytes immediately before the previous line
            // ending are needed to determine whether that line was empty.
            if start > 0 && !empty_line(text,start) {
                var previous = start-1;
                if previous > 0 && text[previous-1] == '\r' { previous -= 1; }
                if previous == 0 || text[previous-1] == '\n' {
                    if pos == start { anchor = pos; } else { start = following; }
                }
            }
        } else {
            if empty_line(text,start) && !empty_line(text,following)
               && pos == prev_grapheme(text,following) { start = following; }
            else { anchor = pos; }
        }
        let result = scan_motion(text,window,range(anchor,start),abs(delta));
        if extend { anchor = put_cursor(text,r,result.head,true,aligned).anchor; }
        ranges[index] = range(anchor,result.head);
    }
}

fn move_paragraph(text: const u8[:], r: Range, delta: i64, extend: bool) -> Range {
    var ranges = [r];
    move_paragraphs(text,ranges,delta,extend,-1,false);
    return ranges[0];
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
