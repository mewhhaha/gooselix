// helix-core/src/completion.rs and the word/path providers from helix-term.
namespace completion;

import dictionary;
import core.selection;
import stdx.path;

enum Provider { Lsp, Path, Word }

struct CompletionItem {
    provider: Provider,
    label: const u8[:],
    kind: const u8[:] = "",
    documentation: const u8[:] = "",
    start: i64, end: i64,
}

fn word_edit(text: const u8[:], cursor: i64) -> hx::Range {
    var p = cursor;
    while p > 0 && hx::char_is_word(hx::char_before(text, p)) { p = hx::prev_char(text, p); }
    hx::range(p, cursor)
}

fn word_edits(text: const u8[:], ranges: const hx::Range[:], primary: i64, out: hx::Range[>..]&) {
    if ranges.len == 0 { return; }
    let edit = word_edit(text, hx::cursor(text, ranges[primary]));
    for r, i in ranges {
        if i == primary { continue; }
        let candidate = word_edit(text, hx::cursor(text, r));
        if (candidate.anchor <= edit.head && edit.anchor <= candidate.head) ||
           (out.len > 0 && candidate.anchor <= out[out.len - 1].head) { continue; }
        out.push(candidate);
    }
    out.push(edit);
    sort(out) { a, b => a.anchor < b.anchor };
}

fn score(label: const u8[:], query: const u8[:]) -> i64 {
    if query.len == 0 { return 0; }
    if starts_with(label, query) { return 100000 - label.len; }
    var p = 0;
    var total = 0;
    var adjacent = true;
    while p < label.len {
        let c, next = hx::decode_char(label, p);
        p = next;
        let q = total;
        if q >= query.len { break; }
        let ch, following = hx::decode_char(query, q);
        if hx::simple_case_fold(c) == hx::simple_case_fold(ch) {
            total = following;
        } else { adjacent = false; }
        if total == query.len { return (if adjacent { 50000 } else { 10000 }) - p; }
    }
    -1
}

fn words<F>(text: const u8[:], cursor: i64) {
    let r = word_edit(text, cursor);
    let query = hx::fragment(text, r);
    if query.len == 0 { return; }
    var seen = dictionary<const u8[:],bool> {};
    var p = 0;
    while p < text.len && seen.count < 512 {
        let ch, next = hx::decode_char(text, p);
        if !hx::char_is_word(ch) { p = next; continue; }
        let start = p;
        p = next;
        while p < text.len && hx::char_is_word(hx::char_at(text, p)) { p = hx::next_char(text, p); }
        if start <= cursor && cursor <= p { continue; }
        let word = text[start..p];
        if word.len > 256 || word == query || score(word, query) < 0 || !seen.insert(word, true) { continue; }
        F(CompletionItem { provider: Provider.Word, label: word, kind: "word", start: r.anchor, end: cursor, .. });
    }
}

fn source_filename_len(source: const u8[:]) -> i64 {
    let uri = starts_with(source, "file://");
    var p = 0;
    for c, i in source {
        if c == '/' { p = i + 1; }
        else if uri && c == '%' && i + 3 <= source.len && source[i + 1] == '2' &&
                (source[i + 2] == 'f' || source[i + 2] == 'F') { p = i + 3; }
    }
    source.len - p
}

fn path_prefix(text: const u8[:], cursor: i64) -> const u8[:] {
    var p = cursor;
    while p > 0 && cursor - p < 1000 {
        let c = text[p - 1];
        if c <= ' ' || c == '"' || c == '\'' || c == '(' || c == '[' || c == '{' || c == '=' { break; }
        p--;
    }
    text[p..cursor]
}
