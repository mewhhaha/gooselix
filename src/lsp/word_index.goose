// helix-view/src/handlers/word_index.rs. Reference-count words from every
// open buffer, adjusting counts around each edit. Only unique strings
// live in the pool and removing the last occurrence recycles its storage.
namespace word_index;

import core.completion;
import core.diff;
import lsp.word_changes;
import platform.linux;

// A three-byte word plus its separator can occupy as little as four
// bytes. Store each index field separately so even the densest supported
// document fits the same Wasm stack budget as the text. Head and next
// slots are one-based, with zero terminating a collision chain.
// These are set only in isolated dictionary workers. Route all
// occurrences of a word to the same worker, including later deletions.
root struct Index {
    partitions: i64 = 1,
    partition: i64 = 0,
    labels: u8[>..] = [],
    starts: u32[>..] = [],
    sizes: u8[>..] = [],
    occurrences: u32[>..] = [],
    links: u32[>..] = [],
    heads: u32[>..] = [],
    distinct: i64 = 0,
    generation: i64 = 0,
    // At most fifty Unicode scalar values, up to four bytes each. A free
    // entry can be reused for a word of the same size without moving labels.
    free: u32[201] = [0; 201],
}
var words = Index {};

root struct Search {
    generation: i64 = -1,
    pattern: u8[>..] = [],
    matches: u32[>..] = [],
}
var cached = Search {};


fn label(i: i64) -> const u8[:] {
    let a = words.starts[i] as i64;
    words.labels[a..a + words.sizes[i]]
}

fn bucket(key: u64) -> i64 { (key & ((words.heads.len - 1) as u64)) as i64 }

fn find_word(word: const u8[:], key: u64) -> i64, i64 {
    if words.heads.len == 0 { return -1, -1; }
    var prior = -1;
    var at = (words.heads[bucket(key)] as i64) - 1;
    while at >= 0 {
        if label(at) == word { return at, prior; }
        prior = at;
        at = (words.links[at] as i64) - 1;
    }
    return -1, prior;
}

fn count(word: const u8[:]) -> i64 {
    let at, _ = find_word(word, word.hash());
    if at < 0 { return 0; }
    words.occurrences[at]
}

fn chain(i: i64, key: u64) {
    let at = bucket(key);
    words.links[i] = words.heads[at];
    words.heads[at] = (i + 1) as u32;
}

fn rehash(n: i64) {
    words.heads.clear();
    words.heads.resize(n, 0);
    for value, i in words.occurrences {
        if value > 0 { chain(i, label(i).hash()); }
    }
}

fn clear() {
    words.generation++;
    words.labels.clear();
    words.starts.clear();
    words.sizes.clear();
    words.occurrences.clear();
    words.links.clear();
    words.heads.clear();
    words.distinct = 0;
    words.free = [0; 201];
    cached.matches.clear();
    cached.pattern.clear();
}

// Existing slots are always in ascending label order. Only pack when
// the incoming word cannot fit in a matching free slot or at the end.
fn compact_words() {
    words.generation++;
    var end = 0;
    var keep = 0;
    for value, i in words.occurrences {
        if value == 0 { continue; }
        let length = words.sizes[i] as i64;
        if keep != i {
            words.labels[end..end + length].move_from(label(i));
            words.starts[keep] = end as u32;
            words.sizes[keep] = words.sizes[i];
            words.occurrences[keep] = value;
        }
        keep++;
        end += length;
    }
    words.labels.pop_n(words.labels.len - end);
    words.starts.pop_n(words.starts.len - keep);
    words.sizes.pop_n(words.sizes.len - keep);
    words.occurrences.pop_n(words.occurrences.len - keep);
    words.links.pop_n(words.links.len - keep);
    words.free = [0; 201];
    rehash(if keep == 0 { 0 } else { words.heads.len });
}

fn adjust_word(word: const u8[:], delta: i64, limit: i64) {
    let key = word.hash();
    if words.partitions > 1 && ((key >> 32) as i64)%words.partitions != words.partition { return; }
    let at, prior = find_word(word, key);
    if at < 0 {
        if delta <= 0 || word.len == 0 || word.len >= words.free.len { return; }
        if words.heads.len == 0 { rehash(64); }
        else if words.distinct >= words.heads.len && words.heads.len * 2 <= limit / 4 { rehash(words.heads.len * 2); }
        var i = (words.free[word.len] as i64) - 1;
        if i >= 0 {
            words.free[word.len] = words.links[i];
            let start = words.starts[i] as i64;
            words.labels[start..start + word.len].move_from(word);
            words.occurrences[i] = delta as u32;
        } else {
            if words.labels.len > limit - word.len || words.starts.len >= limit / 4 {
                if words.distinct == words.starts.len { return; }
                compact_words();
                if words.labels.len > limit - word.len || words.starts.len >= limit / 4 { return; }
                if words.heads.len == 0 { rehash(64); }
            }
            i = words.starts.len;
            words.starts.push(words.labels.len as u32);
            words.sizes.push(word.len as u8);
            words.occurrences.push(delta as u32);
            words.links.push(0);
            words.labels.append(word);
        }
        chain(i, key);
        words.distinct++;
        words.generation++;
        return;
    }
    let n = words.occurrences[at] + delta;
    if n > 0 { words.occurrences[at] = n as u32; return; }
    if prior >= 0 { words.links[prior] = words.links[at]; }
    else { words.heads[bucket(key)] = words.links[at]; }
    words.occurrences[at] = 0;
    words.links[at] = words.free[word.len];
    words.free[word.len] = (at + 1) as u32;
    words.distinct--;
    words.generation++;
    if words.distinct == 0 { compact_words(); }
}

// A qualifying word spans at least three grapheme clusters, each beginning
// with a word character, and at most fifty Unicode scalar values.
fn adjust(text: const u8[:], delta: i64) {
    let limit = min(unix::document_limit(), 4294967295);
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
            if graphemes >= 3 && chars <= MAX_WORD_LEN { adjust_word(text[start..p], delta, limit); }
            graphemes = 0;
            chars = 0;
        }
        p = end;
    }
    if graphemes >= 3 && chars <= MAX_WORD_LEN { adjust_word(text[start..], delta, limit); }
}

fn update(old: const u8[:], text: const u8[:], edits: const diff::Change[:] = []) {
    edited_windows(old, text, edits) { removed, inserted =>
        if removed != inserted {
            adjust(removed, -1);
            adjust(inserted, 1);
        }
    };
}

// The word provider uses Nucleo's smart case. The menu applies a
// separate case-insensitive score with a preference for prefix matches.
// Only an ASCII extension can safely start from an earlier match set.
// Appending a combining character can change the preceding grapheme.
fn can_refine(query: const u8[:]) -> bool {
    if words.generation != cached.generation { return false; }
    if query == cached.pattern { return true; }
    if !starts_with(query, cached.pattern) { return false; }
    for ch in query {
        if ch >= 128 || !hx::char_is_word(ch) { return false; }
    }
    true
}

fn candidates<F>(query: const u8[:], cancel_fd: i64 = -1) {
    var matcher = fuzzy::Matcher {};
    fuzzy::parse(matcher, query, false, false);
    let refine = can_refine(query);
    let size = if refine { cached.matches.len } else { words.occurrences.len };
    var next: u32[>..] = [];
    var bytes = 0;
    for n in size {
        if cancel_fd >= 0 && (n & 4095) == 0 && unix::hx_poll(cancel_fd, -1, 1, 0) > 0 { return; }
        let i = if refine { cached.matches[n] as i64 } else { n };
        if words.occurrences[i] == 0 { continue; }
        let word = label(i);
        let score = fuzzy::score(matcher, word);
        if score < 0 { continue; }
        bytes += word.len+16;
        if bytes <= 2097152 && next.len <= 32768 { next.push(i as u32); }
        F(i, score);
    }
    if bytes <= 2097152 && next.len <= 32768 {
        cached.pattern.clear();
        cached.pattern.append(query);
        cached.matches.clear();
        cached.matches.append(next);
        cached.generation = words.generation;
    }
}

fn tie(a: i64, b: i64) -> bool {
    // The Rust hash map randomizes equal scores. Keep tied labels stable
    // in the editor, using frequency then byte order for repeatable menus.
    if words.occurrences[a] != words.occurrences[b] { return words.occurrences[a] > words.occurrences[b]; }
    alphabetic(label(a), label(b))
}

fn alphabetic(left: const u8[:], right: const u8[:]) -> bool {
    for i in min(left.len, right.len) {
        if left[i] != right[i] { return left[i] < right[i]; }
    }
    left.len < right.len
}

// The index returns every matching word, including the typed prefix. The
// completion provider removes that prefix before showing its menu.
fn matches<F>(query: const u8[:]) {
    var ids: u32[>..] = [];
    var scores: u16[>..] = [];
    scores.resize(words.occurrences.len, 0);
    candidates(query) { id, score =>
        ids.push(id as u32);
        scores[id] = score as u16;
    };
    sort(ids) { a, b => if scores[a] != scores[b] { scores[a] < scores[b] } else { tie(a, b) } };
    for id in ids { F(label(id)); }
}

struct Candidate { slot: i64, score: i64, provider_score: i64 }

// Helix offers every match. Only a manual request in an enormous file can
// have more of them than this.
let PAGE: i64 = 65536;

fn precedes(a: Candidate, b: Candidate) -> bool {
    if a.score != b.score { return a.score > b.score; }
    if a.provider_score != b.provider_score { return a.provider_score < b.provider_score; }
    tie(a.slot, b.slot)
}

// A bounded heap keeps the worst visible entry at the root. When a
// common prefix matches most of the dictionary, discarded entries need
// only one comparison. Sorting once at the end preserves the full order.
fn offer(entries: Candidate[>..]&, item: Candidate) {
    if entries.len < PAGE {
        var index = entries.len;
        entries.push(item);
        while index > 0 {
            let parent = (index-1)/2;
            if !precedes(entries[parent], item) { break; }
            entries[index] = entries[parent];
            index = parent;
        }
        entries[index] = item;
        return;
    }
    if !precedes(item, entries[0]) { return; }
    var index = 0;
    while index*2+1 < PAGE {
        var child = index*2+1;
        if child+1 < PAGE && precedes(entries[child], entries[child+1]) { child++; }
        if !precedes(item, entries[child]) { break; }
        entries[index] = entries[child];
        index = child;
    }
    entries[index] = item;
}

// Apply both scores before limiting visible entries. A strong match near
// the end of a large dictionary can outrank the matches of the first page.
fn ranked<F>(query: const u8[:], divisor: i64, cancel_fd: i64 = -1) {
    var entries: Candidate[>..] = [];
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, query);
    candidates(query, cancel_fd) { id, raw =>
        let value = label(id);
        if value != query {
            let score = completion::filter_score(matcher, value);
            if score >= 0 {
                offer(entries, Candidate {id, score/divisor, raw});
            }
        }
    };
    sort(entries) { a, b => precedes(a, b) };
    for item in entries { F(item); }
}

fn suggestions<F>(query: const u8[:], divisor: i64, cancel_fd: i64 = -1) {
    ranked(query, divisor, cancel_fd) { item => F(label(item.slot)); };
}
