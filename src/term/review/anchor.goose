// helix-term/src/review/anchor.rs. Anchor ranges count Unicode scalar values.
// Index checkpoints accelerate conversion without allocating an offset for
// every character or line of a large file.
namespace review;

import term.review.model;
import vcs.diff;

struct Position { byte: i64 = 0, scalar: i64 = 0, row: i64 = 0, line_start: i64 = 0 }

root struct Index {
    points: Position[>..] = [],
    chars: i64 = 0, lines: i64 = 1,
}

fn index_text(input: const u8[:], index: Index&) {
    index.points.clear();
    var pos = Position {};
    index.points.push(pos);
    while pos.byte < input.len {
        if input[pos.byte] == '\n' { pos.row++; pos.line_start = pos.scalar + 1; }
        pos.byte = hx::next_char(input, pos.byte);
        pos.scalar++;
        if (pos.scalar & 255) == 0 { index.points.push(pos); }
    }
    index.chars = pos.scalar;
    index.lines = pos.row + 1;
}

fn position(input: const u8[:], index: const Index&, scalar: i64) -> Position {
    let count = clamp(scalar, 0, index.chars);
    var pos = index.points[count >> 8];
    while pos.scalar < count {
        if input[pos.byte] == '\n' { pos.row++; pos.line_start = pos.scalar + 1; }
        pos.byte = hx::next_char(input, pos.byte);
        pos.scalar++;
    }
    pos
}

fn byte_at(input: const u8[:], index: const Index&, scalar: i64) -> i64 {
    if input.len == index.chars { return scalar; }
    position(input, index, scalar).byte
}

fn scalar_at(input: const u8[:], index: const Index&, byte: i64) -> i64 {
    if input.len == index.chars { return byte; }
    var a = 0;
    var b = index.points.len;
    while a + 1 < b {
        let mid = (a + b) / 2;
        if index.points[mid].byte <= byte { a = mid; }
        else { b = mid; }
    }
    var pos = index.points[a];
    while pos.byte < byte { pos.byte = hx::next_char(input, pos.byte); pos.scalar++; }
    pos.scalar
}

fn line_start(input: const u8[:], index: const Index&, row: i64) -> i64 {
    if row <= 0 { return 0; }
    if row >= index.lines { return index.chars; }
    var a = 0;
    var b = index.points.len;
    while a + 1 < b {
        let mid = (a + b) / 2;
        if index.points[mid].row <= row { a = mid; }
        else { b = mid; }
    }
    var pos = index.points[a];
    while pos.byte < input.len && pos.row < row {
        if input[pos.byte] == '\n' { pos.row++; pos.line_start = pos.scalar + 1; }
        pos.byte = hx::next_char(input, pos.byte);
        pos.scalar++;
    }
    pos.line_start
}

fn line_range(input: const u8[:], index: const Index&, args: const Arguments&, err: u8[>..]&) -> i64, i64 {
    let line = number(args, "line", err);
    if line < 0 { return -1, -1; }
    let last = number(args, "end-line", err, line);
    if last < 0 { return -1, -1; }
    if line == 0 || last < line || last > index.lines {
        err.append("Review line range is outside the file");
        return -1, -1;
    }
    let start_line = line_start(input, index, line - 1);
    let next_line = line_start(input, index, line);
    let column = number(args, "start-column", err, 1);
    if column < 0 { return -1, -1; }
    if column == 0 || column > next_line - start_line + 1 {
        err.append("Start column is outside the line");
        return -1, -1;
    }
    let start = start_line + column - 1;
    var end = line_start(input, index, last);
    if has(args, "end-column") {
        let stop = number(args, "end-column", err, 1);
        if stop < 0 { return -1, -1; }
        let final = line_start(input, index, last - 1);
        if stop == 0 || stop > end - final + 1 {
            err.append("End column is outside the line");
            return -1, -1;
        }
        end = final + stop - 1;
    }
    if start > end { err.append("Review range is reversed"); return -1, -1; }
    return start, end;
}

fn base_line_visible(input: const u8[:], index: const Index&, hunks: const vcs::Hunk[:], scalar: i64) -> bool {
    let pos = position(input, index, scalar);
    if pos.line_start == index.chars { return false; }
    let at = vcs::hunk_at(hunks, pos.row, false, true);
    return at >= 0 && pos.row < hunks[at].before_end;
}

fn new_anchor(s: Store&, input: const u8[:], index: const Index&, start: i64, end: i64, reference: Field) -> Anchor {
    let a = byte_at(input, index, start);
    let b = byte_at(input, index, end);
    let quote_end = byte_at(input, index, min(end, start + 1024));
    let before = byte_at(input, index, max(0, start - 40));
    let after = byte_at(input, index, min(index.chars, end + 40));
    Anchor {
        base: reference.a >= 0, reference: reference, start: start as u64, end: end as u64,
        quote: put(s, input[a..quote_end]), prefix: put(s, input[before..a]), suffix: put(s, input[b..after]),
        selection_hash: digest(s, input[a..b]),
    }
}

fn hash_matches(input: const u8[:], expected: const u8[:]) -> bool {
    var hash: u8[>..] = [];
    wrt::sha256_hex(input, hash);
    return hash == expected;
}

fn selection_matches(s: const Store&, anchor: Anchor, input: const u8[:], index: const Index&,
                     start: u64, end: u64) -> bool {
    if start > end || end > index.chars as u64 || end - start != anchor.end - anchor.start { return false; }
    let bytes = input[byte_at(input, index, start as i64)..byte_at(input, index, end as i64)];
    if !starts_with(bytes, text(s, anchor.quote)) { return false; }
    return anchor.selection_hash.a < 0 || hash_matches(bytes, text(s, anchor.selection_hash));
}

fn context_matches(s: const Store&, anchor: Anchor, before: const u8[:], after: const u8[:]) -> bool {
    let prefix = text(s, anchor.prefix);
    let suffix = text(s, anchor.suffix);
    let left = if prefix.len == 0 { before.len == 0 } else { ends_with(before, prefix) };
    let right = if suffix.len == 0 { after.len == 0 } else { starts_with(after, suffix) };
    left || right
}

enum Outcome { NotFound, Found, Ambiguous, SearchExhausted, BaseUnavailable }

struct Location {
    outcome: Outcome = Outcome.NotFound,
    start: i64 = -1, end: i64 = -1, start_line: i64 = 0, start_column: i64 = 0, end_line: i64 = 0,
    diff_available: bool = true, visible: bool = true,
}

fn location(input: const u8[:], index: const Index&, start: i64, end: i64) -> Location {
    let a = position(input, index, start);
    let b = position(input, index, if end > start { end - 1 } else { end });
    Location {
        outcome: Outcome.Found, start: start, end: end,
        start_line: a.row + 1, start_column: start - a.line_start + 1, end_line: b.row + 1, ..
    }
}

// Match every unresolved quote in one Aho-Corasick scan. The sidecar is
// bounded to 8 MiB, so all trie and pattern indices fit in a signed word.
// Indexing the entire quote avoids rescanning long common suffixes.
struct Node {
    byte: u8 = 0, first: i32 = -1, sibling: i32 = -1,
    failure: i32 = 0, output: i32 = -1, pattern: i32 = -1, empty: i32 = 0,
}

struct Search {
    thread: i64, next: i64 = -1, remaining: i64 = 4096, budget: i64,
    found_start: i64 = -1, found_end: i64 = -1, done: bool = false,
}

root struct Searcher {
    nodes: Node[>..] = [],
    roots: i64[256] = [-1; 256],
    patterns: Search[>..] = [],
    hits: i64 = 0, remaining: i64 = 0,
}

fn edge(trie: const Searcher&, from: i64, byte: u8) -> i64 {
    if from == 0 { return trie.roots[byte]; }
    var i = trie.nodes[from].first;
    while i >= 0 {
        if trie.nodes[i].byte == byte { return i; }
        if trie.nodes[i].byte > byte { break; }
        i = trie.nodes[i].sibling;
    }
    -1
}

fn insert_quote(trie: Searcher&, quote: const u8[:], thread: i64, budget: i64) {
    if trie.nodes.len == 0 { trie.nodes.push(Node {}); }
    var at = 0;
    for byte in quote {
        var next = edge(trie, at, byte);
        if next < 0 {
            next = trie.nodes.len;
            if at == 0 { trie.roots[byte] = next; }
            // Keep each transition list in byte order so failure links
            // and overlapping empty-pattern reports follow the same BFS.
            var sibling = trie.nodes[at].first;
            var previous: i32 = -1;
            while sibling >= 0 && trie.nodes[sibling].byte < byte {
                previous = sibling;
                sibling = trie.nodes[sibling].sibling;
            }
            trie.nodes.push(Node { byte: byte, sibling: sibling, .. });
            if previous < 0 { trie.nodes[at].first = next as i32; }
            else { trie.nodes[previous].sibling = next as i32; }
        }
        at = next;
    }
    let n = trie.patterns.len;
    trie.patterns.push(Search { thread: thread, next: trie.nodes[at].pattern, budget: budget, .. });
    trie.nodes[at].pattern = n as i32;
    trie.remaining++;
}

fn advance(trie: const Searcher&, node: i64, byte: u8) -> i64 {
    var at = node;
    loop {
        let next = edge(trie, at, byte);
        if next >= 0 { return next; }
        if at == 0 { return 0; }
        at = trie.nodes[at].failure;
    }
}

fn build(trie: Searcher&) {
    var pending: i32[>..] = [0];
    let empty = trie.nodes[0].pattern >= 0;
    if empty { trie.nodes[0].empty = 1; }
    var p = 0;
    while p < pending.len {
        let node = pending[p];
        var child = trie.nodes[node].first;
        while child >= 0 {
            let item = trie.nodes[child];
            let failed: i32 = if node == 0 { 0 } else { advance(trie, trie.nodes[node].failure, item.byte) as i32 };
            trie.nodes[child].failure = failed;
            if empty && node != 0 { trie.nodes[child].empty = trie.nodes[failed].empty; }
            trie.nodes[child].output = if trie.nodes[failed].pattern >= 0 { failed } else { trie.nodes[failed].output };
            pending.push(child);
            child = item.sibling;
        }
        // In the reference automaton, an empty pattern is inherited
        // through failure transitions and also emitted by every state.
        // Two empty hits at one position make a zero-width note ambiguous.
        if empty && node != 0 { trie.nodes[node].empty++; }
        p++;
    }
}

fn check_candidate(s: const Store&, input: const u8[:], index: const Index&, state: Search&,
                   anchor: Anchor, at: i64) -> Outcome {
    if at < input.len && (input[at] & 192) == 128 { return Outcome.NotFound; }
    let start = scalar_at(input, index, at);
    let count = anchor.end - anchor.start;
    if count > (index.chars - start) as u64 { return Outcome.NotFound; }
    let end = start + count as i64;
    let last = byte_at(input, index, end);
    if !context_matches(s, anchor, input[..at], input[last..]) { return Outcome.NotFound; }
    let cost = if anchor.selection_hash.a >= 0 { last - at } else { 0 };
    if state.remaining <= 0 || state.budget < cost { return Outcome.SearchExhausted; }
    state.remaining--;
    state.budget -= cost;
    if text(s, anchor.quote).len > last - at { return Outcome.NotFound; }
    if anchor.selection_hash.a >= 0 && !hash_matches(input[at..last], text(s, anchor.selection_hash)) {
        return Outcome.NotFound;
    }
    if state.found_start >= 0 { return Outcome.Ambiguous; }
    state.found_start = start;
    state.found_end = end;
    Outcome.Found
}

fn relocate(trie: Searcher&, s: const Store&, input: const u8[:], index: const Index&, results: Location[:]) {
    if trie.patterns.len == 0 { return; }
    build(trie);
    var node = 0;
    var pos = 0;
    while pos <= input.len && trie.remaining > 0 && trie.hits <= 1048576 {
        if pos > 0 { node = advance(trie, node, input[pos - 1]); }
        var matched = node;
        var empty = trie.nodes[node].empty;
        while matched >= 0 && trie.remaining > 0 && trie.hits <= 1048576 {
            var id: i64 = trie.nodes[matched].pattern;
            while id >= 0 && trie.remaining > 0 && trie.hits <= 1048576 {
                let state .= trie.patterns[id];
                trie.hits++;
                if !state.done && trie.hits <= 1048576 {
                    let idx = state.thread;
                    let anchor = s.threads[idx].original_anchor;
                    let at = pos - (anchor.quote.b - anchor.quote.a);
                    let outcome = check_candidate(s, input, index, state, anchor, at);
                    if outcome == Outcome.SearchExhausted || outcome == Outcome.Ambiguous {
                        state.done = true;
                        trie.remaining--;
                        results[idx].outcome = outcome;
                    }
                }
                id = state.next;
            }
            if matched == 0 && empty > 1 { empty--; continue; }
            matched = trie.nodes[matched].output;
        }
        pos++;
    }
    for state in trie.patterns {
        if state.done { continue; }
        if trie.hits > 1048576 { results[state.thread].outcome = Outcome.SearchExhausted; }
        else if state.found_start >= 0 {
            results[state.thread] = location(input, index, state.found_start, state.found_end);
        }
    }
}

fn locate_threads(s: const Store&, input: const u8[:], index: const Index&, selected: const i64[:],
                  results: Location[:]) {
    if selected.len == 0 { return; }
    var hash: u8[>..] = [];
    wrt::sha256_hex(input, hash);
    var trie = Searcher {};
    // Pattern chains prepend, so insert backwards for stable hit order.
    for n in selected.len {
        let id = selected[selected.len - n - 1];
        let entry = s.threads[id];
        let anchor = entry.original_anchor;
        let old = if entry.anchor.base { entry.snapshot.base_content_hash } else { entry.snapshot.content_hash };
        if text(s, old) == hash && selection_matches(s, anchor, input, index, anchor.start, anchor.end) {
            results[id] = location(input, index, anchor.start as i64, anchor.end as i64);
        } else if text(s, entry.anchor_content_hash) == hash {
            if selection_matches(s, anchor, input, index, entry.anchor.start, entry.anchor.end) {
                results[id] = location(input, index, entry.anchor.start as i64, entry.anchor.end as i64);
            }
        } else {
            insert_quote(trie, text(s, anchor.quote), id, max(input.len * 2, 65536));
        }
    }
    relocate(trie, s, input, index, results);
}
