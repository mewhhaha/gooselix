// Single-line editing shared by command prompts and picker queries.
namespace line;
import std;
import stdx.named;
import core.chars;
import core.graphemes;
import core.line_ending;
import term.keymap;

fn replace(s: u8[>..]&, pos: i64&, a: i64, b: i64, by: const u8[:]) {
    let n = s.len;
    let offset = by.len-(b-a);
    if offset > 0 {
        s.resize(n+offset, 0);
        for i in n-b { s[n+offset-1-i] = s[n-1-i]; }
    } else if offset < 0 {
        for i in b..n { s[i+offset] = s[i]; }
        s.pop_n(-offset);
    }
    for ch, i in by { s[a+i] = ch; }
    pos = a+by.len;
}

// helix-term/src/ui/prompt.rs uses whitespace and the platform path
// separator for both command prompts and picker queries. Punctuation
// inside filenames and command arguments stays part of the word.
fn word_separator(ch: i64) -> bool { ch == '/' || hx::char_is_space(ch) }

fn word_left(s: const u8[:], pos: i64) -> i64 {
    // At EOF the Rust implementation starts on the last scalar, then
    // searches strictly before the preceding character for a separator.
    var p = hx::prev_char(s, if pos == s.len { hx::prev_char(s, pos) } else { pos });
    while p > 0 && !word_separator(hx::char_before(s, p)) { p = hx::prev_char(s, p); }
    return p;
}

fn word_right(s: const u8[:], pos: i64) -> i64 {
    var p = pos;
    while p < s.len && !word_separator(hx::char_at(s, p)) { p = hx::next_char(s, p); }
    while p < s.len && word_separator(hx::char_at(s, p)) { p = hx::next_char(s, p); }
    return p;
}

// A place to move to, or the end of the text to delete.
enum Target { Previous, Next, Start, End, PreviousWord, NextWord }

let MOVES: Named<Target>[12] = [
    Named { "left", Target.Previous }, Named { "C-b", Target.Previous },
    Named { "right", Target.Next }, Named { "C-f", Target.Next },
    Named { "home", Target.Start }, Named { "C-a", Target.Start },
    Named { "end", Target.End }, Named { "C-e", Target.End },
    Named { "C-left", Target.PreviousWord }, Named { "A-b", Target.PreviousWord },
    Named { "C-right", Target.NextWord }, Named { "A-f", Target.NextWord },
];
let DELETIONS: Named<Target>[13] = [
    Named { "backspace", Target.Previous }, Named { "C-h", Target.Previous }, Named { "S-backspace", Target.Previous },
    Named { "del", Target.Next }, Named { "C-d", Target.Next },
    Named { "C-w", Target.PreviousWord }, Named { "A-backspace", Target.PreviousWord },
    Named { "C-backspace", Target.PreviousWord },
    Named { "A-d", Target.NextWord }, Named { "C-del", Target.NextWord }, Named { "A-del", Target.NextWord },
    Named { "C-u", Target.Start }, Named { "C-k", Target.End },
];

fn target_place(s: const u8[:], pos: i64, target: Target) -> i64 {
    match target {
        Previous => hx::prev_grapheme(s, pos, false, false),
        Next => hx::next_grapheme(s, pos, false, false),
        Start => 0,
        End => s.len,
        PreviousWord => word_left(s, pos),
        NextWord => word_right(s, pos),
    }
}

// Only edits recalculate completions, even those that remove nothing.
fn travel(s: const u8[:], pos: i64&, key: const u8[:]) -> bool {
    let target, known = MOVES.named(key);
    if known { pos = target_place(s, pos, target); }
    known
}

fn edit(s: u8[>..]&, pos: i64&, key: const u8[:], insert: bool = true) -> bool {
    if travel(s, pos, key) { return true; }
    let target, known = DELETIONS.named(key);
    if known {
        let place = target_place(s, pos, target);
        replace(s, pos, min(pos, place), max(pos, place), "");
        return true;
    }
    if !insert { return false; }
    let c = keys::printable(key);
    if c < 0 { return false; }
    var encoded: u8[>..] = [];
    push_utf8(encoded, c);
    let start = pos;
    replace(s, pos, pos, pos, encoded);
    pos = hx::next_grapheme(s, start, false, false);
    true
}

// A filtered picker snapshot knows both its row count and its last
// selection. Seek from that selection or the nearest end of the list.
// An invalidated or unpublished selection has a negative byte offset.
fn row_start(s: const u8[:], row: i64, total: i64, previous: i64 = -1, byte: i64 = -1) -> i64 {
    if row <= 0 { return 0; }
    if row >= total || s.len == 0 { return s.len; }
    var from = 0;
    var start = 0;
    if previous >= 0 && previous < total && byte >= 0 && byte <= s.len && abs(row-previous) < row {
        from = previous;
        start = byte;
    }
    if total-row < abs(row-from) {
        from = total;
        start = s.len + (if s[s.len-1] == '\n' { 0 } else { 1 });
    }
    if row > from { return start + hx::nth_newline(s[start..], row-from); }
    while row < from {
        start = hx::line_start(s, start-1);
        from -= 1;
    }
    start
}

fn nth(s: const u8[:], index: i64, previous: i64 = -1, byte: i64 = -1) -> const u8[:] {
    if index < 0 { return ""; }
    let start = if index == previous && byte >= 0 && byte <= s.len { byte } else { hx::nth_newline(s, index) };
    var past = start;
    while past < s.len && s[past] != '\n' { past += 1; }
    return s[start..past];
}

// Command completion retains the exclusive byte end of each label. The
// prompt and its grid can both jump directly to a selected row on Tab.
fn indexed(s: const u8[:], ends: const i64[:], index: i64) -> const u8[:] {
    let start = if index == 0 { 0 } else { ends[index-1]+1 };
    s[start..ends[index]]
}

fn index_labels(s: const u8[:], ends: i64[>..]&) -> i64 {
    ends.clear();
    var longest = 0;
    var start = 0;
    while start < s.len {
        var end = start;
        while end < s.len && s[end] != '\n' { end++; }
        ends.push(end);
        longest = max(longest, end-start);
        start = end+1;
    }
    longest
}

fn count(s: const u8[:]) -> i64 {
    if s.len == 0 { return 0; }
    return hx::line_count(s);
}

fn add(s: u8[>..]&, part: const u8[:]) {
    if s.len > 0 { s.push('\n'); }
    s.append(part);
}
