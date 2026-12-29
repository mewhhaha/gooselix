// Port of helix-core/src/comment.rs. Toggle the whole selection together
// and preserve indentation, blank lines, Unicode delimiters and margins.
namespace hx;

import std;
import core.chars;
import core.line_ending;
import core.selection;
import core.transaction;

fn skip_space(text: const u8[:], start: i64, end: i64) -> i64 {
    var p = start;
    while p < end && char_is_space(char_at(text, p)) { p = next_char(text, p); }
    return p;
}

fn trim_space_end(text: const u8[:], start: i64, end: i64) -> i64 {
    var p = end;
    while p > start && char_is_space(char_before(text, p)) { p = prev_char(text, p); }
    return p;
}

fn scalar_count(text: const u8[:]) -> i64 {
    var n = 0;
    var i = 0;
    while i < text.len { n += 1; i = next_char(text, i); }
    return n;
}

// The language table encodes multiple comment tokens separated by LF.
// Continue the longest matching token, e.g. /// in a Rust documentation line.
fn get_comment_token(text: const u8[:], line: i64, tokens: const u8[:]) -> const u8[:] {
    if tokens.len == 0 { return ""; }
    let end = line_end(text, line);
    let first = skip_space(text, line, end);
    var longest = 0;
    var start = 0;
    for i in tokens.len + 1 {
        if i == tokens.len || tokens[i] == '\n' {
            let n = i - start;
            if n > longest && first + n <= end && text[first..first+n] == tokens[start..i] {
                longest = n;
            }
            start = i + 1;
        }
    }
    return text[first..first+longest];
}

struct CommentLine { start: i64, first: i64 }

fn toggle_line_comments(text: const u8[:], ranges: const Range[:], token: const u8[:], t: Transaction&) {
    let leader = if token.len == 0 { "#" } else { token };
    var lines: i64[>..] = [];
    selected_line_starts(text, ranges, lines);
    var todo: CommentLine[>..] = [];
    var column = text.len;
    var commented = true;
    var margin = 1;
    for start in lines {
        let end = line_end(text, start);
        let first = skip_space(text, start, end);
        if first >= end { continue; }
        column = min(column, scalar_count(text[start..first]));
        let after = first + leader.len;
        if after > end || text[first..after] != leader { commented = false; }
        if after >= end || text[after] != ' ' { margin = 0; }
        todo.push(CommentLine { start: start, first: first });
    }

    var prefix: u8[>..] = [];
    prefix.append(leader);
    prefix.push(' ');
    for line in todo {
        if commented {
            delete(t, line.first, line.first + leader.len + margin);
        } else {
            var p = line.start;
            for _ in column { p = next_char(text, p); }
            change(t, p, p, prefix);
        }
    }
}

struct BlockComment {
    start: i64,
    end: i64,
    commented: bool,
}

fn find_block_comment(text: const u8[:], r: Range, left: const u8[:], right: const u8[:]) -> BlockComment {
    let start = skip_space(text, lo(r), hi(r));
    let end = trim_space_end(text, start, hi(r));
    let commented = end - start >= left.len + right.len &&
                    text[start..start+left.len] == left && text[end-right.len..end] == right;
    return BlockComment { start: start, end: end, commented: commented };
}

fn toggle_block_comments(text: const u8[:], ranges: const Range[:],
                         open: const u8[:], close: const u8[:], t: Transaction&) {
    let left = if open.len == 0 { "/*" } else { open };
    let right = if close.len == 0 { "*/" } else { close };
    var remove = true;
    var blocks: BlockComment[>..] = [];
    for r in ranges {
        let part = find_block_comment(text, r, left, right);
        if part.start < part.end && !part.commented { remove = false; }
        blocks.push(part);
    }

    var prefix: u8[>..] = [];
    var suffix: u8[>..] = [];
    prefix.append(left);
    prefix.push(' ');
    suffix.push(' ');
    suffix.append(right);
    for b, i in blocks {
        if remove {
            if !b.commented { continue; }
            var a = b.start + left.len;
            var z = b.end - right.len;
            if a < z && text[a] == ' ' { a += 1; }
            if a < z && text[z - 1] == ' ' { z -= 1; }
            delete(t, b.start, a);
            delete(t, z, b.end);
        } else {
            let r = ranges[i];
            let start = lo(r) + t.offset;
            if b.commented || b.start == b.end {
                t.selection.push(range(start, hi(r) + t.offset));
                continue;
            }
            change(t, b.start, b.start, prefix);
            change(t, b.end, b.end, suffix);
            t.selection.push(with_direction(range(start, b.end + t.offset), r.head >= r.anchor));
        }
    }
}

fn split_lines_of_selection(text: const u8[:], ranges: const Range[:], result: Range[>..]&) {
    var lines: i64[>..] = [];
    selected_line_starts(text, ranges, lines);
    for p in lines { result.push(range(p, next_line(text, p))); }
}
