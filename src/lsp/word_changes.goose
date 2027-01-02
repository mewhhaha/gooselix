// helix-view/src/handlers/word_index.rs::changed_windows, WordWindow.
// Edits use byte positions. Count the padding in Unicode scalar values,
// then expand it to whole grapheme clusters before extracting words.
namespace word_index;

import core.chars;
import core.diff;
import core.graphemes;
import platform.linux;

let MAX_WORD_LEN: i64 = 50;

struct Window { first: i64, past: i64 }
struct Delta { old: Window, fresh: Window }

fn around(text: const u8[:], start: i64, end: i64) -> Window, bool {
    var a = start;
    var b = end;
    for _ in MAX_WORD_LEN {
        if a > 0 { a = hx::prev_char(text, a); }
        if b < text.len { b = hx::next_char(text, b); }
        if a == 0 && b == text.len { break; }
    }
    a = hx::floor_grapheme(text, a);
    b = hx::ceil_grapheme(text, b);
    // A single cluster can extend beyond the entire padding. Whether a
    // word on the far side belongs to that cluster may then change.
    if (a > 0 && hx::next_grapheme(text, a) >= start) ||
       (b < text.len && hx::prev_grapheme(text, b) <= end) {
        return Window {0, text.len}, false;
    }
    // Trim partial runs. Otherwise a 51-scalar token clipped at either
    // edge can accidentally remove a different document's 50-letter word.
    if a > 0 && hx::char_is_word(hx::char_at(text, hx::prev_grapheme(text, a))) {
        while a < b && hx::char_is_word(hx::char_at(text, a)) { a = hx::next_grapheme(text, a, true); }
    }
    if b < text.len && hx::char_is_word(hx::char_at(text, b)) {
        while b > a {
            let prev = hx::prev_grapheme(text, b, true);
            if !hx::char_is_word(hx::char_at(text, prev)) { break; }
            b = prev;
        }
    }
    return Window {a, b}, true;
}

fn close_changes(text: const u8[:], left: i64, right: i64) -> bool {
    if right-left <= MAX_WORD_LEN { return true; }
    if right-left > MAX_WORD_LEN*4 { return false; }
    var p = left;
    for _ in MAX_WORD_LEN {
        p = hx::next_char(text, p);
        if p >= right { return true; }
    }
    false
}

fn edited_windows<F>(old: const u8[:], fresh: const u8[:], edits: const diff::Change[:]) {
    if edits.len == 0 {
        let start, end = diff::equal_edges(old, fresh);
        if start == old.len && start == fresh.len { return; }
        let a, ok = around(old, start, old.len-end);
        let b, valid = around(fresh, start, fresh.len-end);
        if ok && valid { F(old[a.first..a.past], fresh[b.first..b.past]); }
        else { F(old, fresh); }
        return;
    }
    // Validate all windows first so a fallback cannot apply earlier
    // deltas twice. Each extra interval needs over 50 retained scalars.
    var changes: Delta[>..] = [];
    var i = 0;
    while i < edits.len {
        let first = edits[i];
        i++;
        while i < edits.len && close_changes(old, edits[i-1].end, edits[i].start) { i++; }
        let a, ok = around(old, first.start, edits[i-1].end);
        let b, valid = around(fresh, first.a, edits[i-1].b);
        if !ok || !valid {
            F(old, fresh);
            return;
        }
        changes.push(Delta {a, b});
    }
    for change in changes {
        F(old[change.old.first..change.old.past], fresh[change.fresh.first..change.fresh.past]);
    }
}
