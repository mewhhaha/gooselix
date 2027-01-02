// helix-view/src/view.rs::object_selections. A split showing the same
// document gets an independent copy. Switching buffers and editing leave
// each view's previous selections intact until a shrink checks containment.
namespace editor;

import core.chars;
import core.selection;
import view.editor;

fn clone_expansions(e: Editor&, source: i64, target: i64) {
    var count = 0;
    for saved in e.syntax_stack { if saved.view == source { count += saved.count; } }
    if count > selection_limit()-e.syntax_ranges.len { return; }
    let frames = e.syntax_stack.len;
    for i in frames {
        var saved = e.syntax_stack[i];
        if saved.view != source { continue; }
        let first = saved.start;
        saved.view = target;
        saved.start = e.syntax_ranges.len;
        for j in saved.count {
            let r = e.syntax_ranges[first+j];
            e.syntax_ranges.push(r);
        }
        e.syntax_stack.push(saved);
    }
}

// Keep saved ranges outside undo history. Popping the latest selection is
// constant time. Closing a pane also releases its older, interleaved frames.
fn clear_expansions(e: Editor&, view: i64, first: i64 = 0) {
    if first >= e.syntax_stack.len { return; }
    var next = first;
    var at = e.syntax_stack[first].start;
    for i in first..e.syntax_stack.len {
        let saved = e.syntax_stack[i];
        if saved.view == view { continue; }
        if i != next {
            for j in saved.count { e.syntax_ranges[at+j] = e.syntax_ranges[saved.start+j]; }
            e.syntax_stack[next] = saved;
            e.syntax_stack[next].start = at;
        }
        at += saved.count;
        next += 1;
    }
    e.syntax_stack.pop_n(e.syntax_stack.len-next);
    e.syntax_ranges.pop_n(e.syntax_ranges.len-at);
}

fn remember_expansion(e: Editor&, ranges: const hx::Range[:], primary: i64) {
    let view = e.tree.focus;
    if ranges.len > selection_limit()-e.syntax_ranges.len { clear_expansions(e, view); }
    if ranges.len > selection_limit()-e.syntax_ranges.len { return; }
    e.syntax_stack.push(Expansion { view: view, start: e.syntax_ranges.len, count: ranges.len, primary: primary });
    append_characters(active_text(e), ranges, e.syntax_ranges);
}

// Helix stores character positions, even if a later edit changes their
// UTF-8 width. Walk the normalized endpoints in increasing order.
fn append_characters(text: const u8[:], ranges: const hx::Range[:], out: hx::Range[>..]&) {
    var pos = 0;
    var count = 0;
    for r in ranges {
        let lo = hx::lo(r);
        let hi = hx::hi(r);
        let a = count+hx::utf8_length(text[pos..lo]);
        let b = a+hx::utf8_length(text[lo..hi]);
        var saved = r;
        saved.anchor = if r.anchor <= r.head { a } else { b };
        saved.head = if r.anchor <= r.head { b } else { a };
        out.push(saved);
        pos = hi;
        count = b;
    }
}

// Turn stored character positions back into bytes, if all are in the text.
fn character_bytes(text: const u8[:], ranges: hx::Range[:]) -> bool {
    var pos = 0;
    var count = 0;
    for &r in ranges {
        let lo = hx::lo(r);
        let hi = hx::hi(r);
        let a = hx::utf8_offset(text[pos..], lo-count);
        if a < 0 { return false; }
        pos += a;
        let b = hx::utf8_offset(text[pos..], hi-lo);
        if b < 0 { return false; }
        let forward = r.anchor <= r.head;
        r.anchor = if forward { pos } else { pos+b };
        r.head = if forward { pos+b } else { pos };
        pos += b;
        count = hi;
    }
    true
}

fn restore_expansion(e: Editor&) -> bool {
    let view = e.tree.focus;
    var i = e.syntax_stack.len;
    while i > 0 {
        i -= 1;
        let saved = e.syntax_stack[i];
        if saved.view != view { continue; }
        let ranges = e.syntax_ranges[saved.start..saved.start+saved.count];
        if !character_bytes(active_text(e), ranges) || !hx::contains_selection(e.ranges, ranges) {
            clear_expansions(e, view);
            return false;
        }
        e.ranges.clear();
        e.ranges.append(ranges);
        e.primary = saved.primary;
        clear_expansions(e, view, i);
        normalize(e);
        return true;
    }
    false
}
