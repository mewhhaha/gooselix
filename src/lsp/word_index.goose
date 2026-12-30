// helix-view/src/handlers/word_index.rs. Reference-count words from every
// open buffer, compensating for edits a line at a time. Only unique strings
// live in the pool and removing the last occurrence recycles its storage.
namespace word_index;

import dictionary;
import slice_pool;
import core.completion;
import core.diff;

struct Entry { start: i64, size: i64, occurrences: i64, next: i64 }
var counts = dictionary<u64, i64> {};
var labels = slice_pool<u8> {};
var entries: Entry[>..] = [];
var available: i64 = -1;

fn label(entry: Entry) -> const u8[:] { labels.items[entry.start..entry.start + entry.size] }

fn find_word(word: const u8[:], key: u64) -> i64, i64 {
    let head .= counts.get(key);
    guard head else { return -1, -1; }
    var prior = -1;
    var at = head;
    while at >= 0 {
        let entry = entries[at];
        if label(entry) == word { return at, prior; }
        prior = at;
        at = entry.next;
    }
    return -1, prior;
}

fn count(word: const u8[:]) -> i64 {
    let at, _ = find_word(word, word.hash());
    if at < 0 { return 0; }
    entries[at].occurrences
}

fn adjust_word(word: const u8[:], delta: i64) {
    let key = word.hash();
    let at, prior = find_word(word, key);
    if at < 0 {
        if delta <= 0 { return; }
        let copy = alloc_copy(labels, word);
        let entry = Entry { labels.items.range_index(copy), word.len, delta, -1 };
        var i = available;
        if i >= 0 {
            available = entries[i].next;
            entries[i] = entry;
        } else {
            i = entries.len;
            entries.push(entry);
        }
        if prior >= 0 { entries[prior].next = i; }
        else { let _ = counts.insert(key, i); }
        return;
    }
    entries[at].occurrences += delta;
    let entry = entries[at];
    if entry.occurrences <= 0 {
        if prior >= 0 { entries[prior].next = entry.next; }
        else if entry.next >= 0 { let _ = counts.insert(key, entry.next); }
        else { let _ = counts.remove(key); }
        free_slice(labels, labels.items[entry.start..entry.start + entry.size]);
        entries[at].next = available;
        available = at;
    }
}

// A qualifying word spans at least three grapheme clusters, each beginning
// with a word character, and at most fifty Unicode scalar values.
fn adjust(text: const u8[:], delta: i64) {
    var p = 0;
    var start = 0;
    var graphemes = 0;
    var chars = 0;
    while p < text.len {
        let ascii = text[p] < 128 && (p + 1 == text.len || text[p + 1] < 128);
        let end = if ascii { p + 1 } else { hx::next_grapheme(text, p) };
        let ch = if ascii { text[p] as i64 } else { hx::char_at(text, p) };
        if hx::char_is_word(ch) {
            if graphemes == 0 { start = p; }
            graphemes++;
            if ascii { chars++; }
            else { for c in text[p..end] { if (c & 192) != 128 { chars++; } } }
        } else {
            if graphemes >= 3 && chars <= 50 { adjust_word(text[start..p], delta); }
            graphemes = 0;
            chars = 0;
        }
        p = end;
    }
    if graphemes >= 3 && chars <= 50 { adjust_word(text[start..], delta); }
}

fn update(old: const u8[:], text: const u8[:]) {
    let prefix, suffix = diff::equal_edges(old, text);
    if prefix == old.len && prefix == text.len { return; }
    var a = prefix;
    var tail = suffix;
    while a > 0 && old[a - 1] != '\n' && old[a - 1] != '\r' { a--; }
    while tail > 0 && old[old.len - tail] != '\n' && old[old.len - tail] != '\r' { tail--; }
    adjust(old[a..old.len - tail], -1);
    adjust(text[a..text.len - tail], 1);
}

struct Candidate { slot: i64, score: i64 }

fn before(a: Candidate, b: Candidate) -> bool {
    if a.score != b.score { return a.score > b.score; }
    let left = entries[a.slot];
    let right = entries[b.slot];
    if left.occurrences != right.occurrences { return left.occurrences > right.occurrences; }
    for i in min(left.size, right.size) {
        let x = labels.items[left.start + i];
        let y = labels.items[right.start + i];
        if x != y { return x < y; }
    }
    left.size < right.size
}

fn rank(candidates: Candidate[>..]&) {
    sort(candidates) { a, b => before(a, b) };
    if candidates.len > 512 { candidates.pop_n(candidates.len - 512); }
}

fn matches<F>(query: const u8[:]) {
    if query.len == 0 { return; }
    var ranked: Candidate[>..] = [];
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, query);
    for entry, i in entries {
        if entry.occurrences <= 0 || label(entry) == query { continue; }
        let score = fuzzy::score(matcher, label(entry));
        if score >= 0 {
            ranked.push(Candidate { i, score });
            if ranked.len == 1024 { rank(ranked); }
        }
    }
    rank(ranked);
    for candidate in ranked { F(label(entries[candidate.slot])); }
}
