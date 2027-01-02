// helix-view/src/handlers/word_index.rs::Hook. The dictionary is built
// lazily, so the first lookup can arrive during an unfinished debounce.
// Retain complete word windows, not a second copy of the editor document.
namespace word_delay;

import core.diff;
import lsp.word_worker;

let DEBOUNCE_MS: i64 = 1000;
let ALL: i64 = -2; // The current unnamed buffer is -1.
let MAX_BYTES: i64 = 2*1024*1024;
let MAX_WINDOWS: i64 = 8192;

struct Window { document: i64, start: i64, split_at: i64, end: i64 }
var windows: Window[>..] = [];
var data: u8[>..] = [];
var deadline: i64 = -1;

fn clear() {
    windows.clear();
    data.clear();
    deadline = -1;
}

fn scalars(text: const u8[:]) -> i64 {
    if text.len > 4000 { return 1001; }
    var n = 0;
    for c in text { if (c & 192) != 128 { n++; } }
    n
}

fn significant(old: const u8[:], fresh: const u8[:], edits: const diff::Change[:]) -> bool {
    if edits.len == 0 {
        let start, tail = diff::equal_edges(old, fresh);
        return scalars(old[start..old.len-tail])+scalars(fresh[start..fresh.len-tail]) > 1000;
    }
    var total = 0;
    for edit in edits {
        total += scalars(old[edit.start..edit.end])+scalars(fresh[edit.a..edit.b]);
        if total > 1000 { return true; }
    }
    false
}

fn contains(document: i64) -> bool {
    for window in windows { if window.document == document { return true; } }
    false
}

// A first large change is immediate. Once a document has pending work,
// even a large edit to that document restarts the shared timer.
fn defer_change(document: i64, old: const u8[:], fresh: const u8[:], edits: const diff::Change[:], now: i64) -> bool {
    if significant(old, fresh, edits) && !contains(document) { return false; }
    let count = windows.len;
    let length = data.len;
    var fits = true;
    word_index::edited_windows(old, fresh, edits) { removed, inserted =>
        if fits && removed != inserted {
            if windows.len >= MAX_WINDOWS || removed.len+inserted.len > MAX_BYTES-data.len { fits = false; }
            else {
                let start = data.len;
                data.append(removed);
                let split_at = data.len;
                data.append(inserted);
                windows.push(Window {document, start, split_at, data.len});
            }
        }
    };
    if !fits {
        // A pathological grapheme or a large paste after typing can
        // exceed the budget. The caller publishes this edit immediately.
        windows.pop_n(windows.len-count);
        data.pop_n(data.len-length);
        return false;
    }
    if windows.len > count {
        deadline = now+DEBOUNCE_MS;
        // Collapse consecutive replacements of the very same window.
        if count > 0 && windows.len == count+1 {
            let a = windows[count-1];
            let b = windows[count];
            if a.document == document && data[a.split_at..a.end] == data[b.start..b.split_at] {
                let end = a.split_at+b.end-b.split_at;
                data[a.split_at..end].move_from(data[b.split_at..b.end]);
                data.pop_n(data.len-end);
                windows[count-1].end = end;
                windows.pop();
            }
        }
    }
    true
}

fn apply(window: Window, reverse: bool, local: bool) {
    let removed = data[window.start..window.split_at];
    let inserted = data[window.split_at..window.end];
    if local {
        if reverse { word_index::adjust(inserted, -1); word_index::adjust(removed, 1); }
        else { word_index::adjust(removed, -1); word_index::adjust(inserted, 1); }
    } else if reverse { word_work::send_delta(inserted, removed); }
    else { word_work::send_delta(removed, inserted); }
}

// A newly forked worker inherits the latest text. Roll back only its
// dictionary, including changes made before the first completion request.
fn rewind(document: i64, local: bool = true) {
    var i = windows.len;
    while i > 0 {
        i--;
        if windows[i].document == document { apply(windows[i], true, local); }
    }
}

fn replay(document: i64, local: bool = true) {
    for window in windows {
        if window.document == document { apply(window, false, local); }
    }
}

fn publish<F>(document: i64 = ALL) {
    if deadline < 0 { return; }
    let local = !word_work::active();
    var retained = 0;
    for &window in windows {
        if window.document == ALL { continue; }
        if document != ALL && window.document != document { retained++; continue; }
        if F(window.document) { apply(window, false, local); }
        window.document = ALL;
    }
    if retained == 0 { clear(); }
}
