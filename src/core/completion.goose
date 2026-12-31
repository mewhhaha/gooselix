// helix-core/src/completion.rs and the word/path providers from helix-term.
namespace completion;

import dictionary;
import core.selection;
import core.fuzzy;
import core.search.matcher;
import stdx.path;
import stdx.path_pattern;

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

// Completion::score uses one fuzzy atom, case-insensitive even for
// capitalized identifiers. Shell/path picker syntax is disabled here.
fn prepare_filter(m: fuzzy::Matcher&, query: const u8[:]) {
    fuzzy::parse(m, query, false, false);
    m.prefer_prefix = true;
    m.completion = true;
    if m.atoms.len > 0 {
        m.atoms[0].fold = true;
        // Atom::new applies CaseMatching::Ignore before deciding whether
        // smart normalization is appropriate for the entire query.
        m.atoms[0].normalize = true;
        for &c in m.needle {
            c = fuzzy::case_fold(c);
            if fuzzy::normalize(c) != c { m.atoms[0].normalize = false; }
        }
    }
}

// Adjacent server options often have the same prefix and differ only
// in the rest of the name. Cache one proven maximum-scoring prefix per
// query. Picker matches still need the full grapheme count for ties.
fn remember_prefix(m: fuzzy::Matcher&, label: const u8[:]) {
    let n = m.needle.len;
    if n > 64 { return; }
    let atom = m.atoms[0];
    var p = 0;
    var unicode = false;
    for target,i in m.needle {
        if p >= label.len || p >= 64 { return; }
        let ch = hx::char_at(label,p);
        if n == 1 && ch == m.last_miss { return; }
        let folded = fuzzy::case_fold(if atom.normalize { fuzzy::normalize(ch) } else { ch });
        if folded != target || (!atom.normalize && folded != ch && hx::char_is_lowercase(ch)) ||
           (i == 0 && fuzzy::bonus_for(fuzzy::Class.Space,fuzzy::classify(ch,false,false),false) != 10) {
            if n == 1 { m.last_miss = ch; }
            return;
        }
        unicode = unicode || ch >= 128;
        p = hx::next_grapheme(label,p,true);
    }
    // With only ASCII bases, attached marks can switch the entire label
    // to byte scoring. Unicode needles cannot match such a label.
    if !unicode && (atom.unicode || p != n) { return; }
    if n == 1 {
        // A one-grapheme label gets a separate exact-match bonus. Keep
        // the next scalar as proof of the second grapheme boundary.
        if p == label.len { return; }
        p = hx::next_char(label,p);
    }
    if p <= 64 { m.menu_prefix.append(label[..p]); }
}

fn filter_score(m: fuzzy::Matcher&, label: const u8[:], single_line: bool = false) -> i64 {
    let n = m.needle.len;
    if n == 0 { return 0; }
    // Each match gets 16 points plus a boundary bonus of ten. The
    // first earns that bonus twice. Only multiple-character patterns
    // get the extra eight prefix points on longer labels.
    let ceiling = n*(16+10) + 10 + (if n == 1 { 0 } else { 8 });
    if m.menu_prefix.len > 0 && starts_with(label,m.menu_prefix) { return ceiling; }
    let raw = fuzzy::score(m,label,false,single_line);
    if raw == ceiling && m.menu_prefix.len == 0 { remember_prefix(m,label); }
    return raw;
}

fn score(label: const u8[:], query: const u8[:]) -> i64 {
    var m = fuzzy::Matcher {};
    prepare_filter(m, query);
    filter_score(m, label)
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

// helix-stdx/src/path.rs::compile_path_regex on Linux, when at least
// one separator is required. Match the suffix of at most 1000 scalars.
var suffix_pattern = hxre::Program {};
var compiled_suffix = false;

fn path_prefix(text: const u8[:], cursor: i64) -> const u8[:] {
    if cursor <= 0 || cursor > text.len { return ""; }
    var a = cursor;
    var slash = false;
    for _ in 1000 {
        if a == 0 || text[a - 1] == '\n' || text[a - 1] == '\r' { break; }
        a = hx::prev_char(text, a);
        if text[a] == '/' { slash = true; }
        if text[a] == ' ' && (a == 0 || text[a - 1] != '\\') { break; }
    }
    if !slash { return ""; }
    if !compiled_suffix {
        compiled_suffix = path::compile_path_regex(suffix_pattern,false,true);
        if !compiled_suffix { return ""; }
    }
    let source = text[a..cursor];
    var machine = hxre::Machine {};
    var iter = hxre::Iter {};
    let hit = hxre::next_match(suffix_pattern, machine, source, iter, source.len, false);
    if hit.start < 0 { return ""; }
    source[hit.start..]
}
