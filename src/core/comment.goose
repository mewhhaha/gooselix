// Port of helix-core/src/comment.rs. Toggle the whole selection together
// and preserve indentation, blank lines, Unicode delimiters and margins.
namespace hx;

import std;
import binary;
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
    while i < text.len {
        if i+8 <= text.len {
            let ascii = ctz(binary::u64le(text,i) & 0x8080808080808080)/8;
            n += ascii;
            i += ascii;
            if ascii == 8 { continue; }
        }
        n += 1;
        i = next_char(text,i);
    }
    return n;
}

// The language table encodes multiple comment tokens separated by LF.
// Continue the longest matching token, e.g. /// in a Rust documentation line.
fn get_comment_token(text: const u8[:], line: i64, tokens: const u8[:]) -> const u8[:] {
    if tokens.len == 0 { return ""; }
    let end = line_end(text, line);
    let first = skip_space(text, line, end);
    return comment_leader(text,first,end,tokens);
}

fn comment_leader(text: const u8[:], first: i64, end: i64, tokens: const u8[:]) -> const u8[:] {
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
    open_len: i64 = 0,
    close_len: i64 = 0,
}

fn match_block_token(text: const u8[:], part: BlockComment&, left: const u8[:], right: const u8[:]) {
    if left.len == 0 || right.len == 0 || left.len + right.len > part.end - part.start { return; }
    // Helix sorts by the longest start, breaking ties by the longest end.
    if left.len < part.open_len || (left.len == part.open_len && right.len <= part.close_len) { return; }
    if text[part.start..part.start+left.len] == left && text[part.end-right.len..part.end] == right {
        part.open_len = left.len;
        part.close_len = right.len;
    }
}

fn find_block_comment(text: const u8[:], r: Range, left: const u8[:], right: const u8[:],
                      tokens: const u8[:] = "") -> BlockComment {
    let start = skip_space(text, lo(r), hi(r));
    let end = trim_space_end(text, start, hi(r));
    var part = BlockComment { start: start, end: end, .. };
    match_block_token(text,part,left,right);
    // Alternate opening and closing tokens in the language table.
    var a = 0;
    var b = -1;
    for i in tokens.len + 1 {
        if i < tokens.len && tokens[i] != '\n' { continue; }
        if b < 0 { b = i; }
        else {
            match_block_token(text,part,tokens[a..b],tokens[b+1..i]);
            a = i + 1;
            b = -1;
        }
    }
    return part;
}

fn find_block_comments(text: const u8[:], ranges: const Range[:], left: const u8[:], right: const u8[:],
                       tokens: const u8[:], blocks: BlockComment[>..]&) -> bool {
    var remove = true;
    var blank = true;
    for r in ranges {
        let part = find_block_comment(text,r,left,right,tokens);
        if part.start < part.end {
            blank = false;
            if part.open_len == 0 { remove = false; }
        }
        blocks.push(part);
    }
    return remove && !blank;
}

fn create_block_comment_transaction(text: const u8[:], ranges: const Range[:], left: const u8[:],
                                     right: const u8[:], blocks: const BlockComment[:], remove: bool,
                                     select: bool, t: Transaction&) {
    var prefix: u8[>..] = [];
    var suffix: u8[>..] = [];
    prefix.append(left);
    prefix.push(' ');
    suffix.push(' ');
    suffix.append(right);
    for b, i in blocks {
        if remove {
            if b.open_len == 0 { continue; }
            var a = b.start + b.open_len;
            var z = b.end - b.close_len;
            if a < z && text[a] == ' ' { a += 1; }
            if a < z && text[z - 1] == ' ' { z -= 1; }
            delete(t, b.start, a);
            delete(t, z, b.end);
        } else {
            let r = ranges[i];
            let start = lo(r) + t.offset;
            if b.open_len > 0 || b.start == b.end {
                if select { t.selection.push(range(start, hi(r) + t.offset)); }
                continue;
            }
            change(t, b.start, b.start, prefix);
            change(t, b.end, b.end, suffix);
            if select {
                t.selection.push(with_direction(range(start, b.end + t.offset), r.head >= r.anchor));
            }
        }
    }
}

fn toggle_block_comments(text: const u8[:], ranges: const Range[:],
                         open: const u8[:], close: const u8[:], t: Transaction&, tokens: const u8[:] = "") {
    let left = if open.len == 0 { "/*" } else { open };
    let right = if close.len == 0 { "*/" } else { close };
    var blocks: BlockComment[>..] = [];
    let remove = find_block_comments(text,ranges,left,right,tokens,blocks);
    create_block_comment_transaction(text,ranges,left,right,blocks,remove,true,t);
}

fn split_lines_of_selection(text: const u8[:], ranges: const Range[:], result: Range[>..]&) {
    var lines: i64[>..] = [];
    selected_line_starts(text, ranges, lines);
    for p,i in lines {
        let end = next_line(text,p);
        result.push(range(p,end));
        // RopeSlice::lines includes an empty trailing line per slice.
        // Selection normalization merges it with a selected following line.
        if end > p && text[end-1] == '\n' && (i+1 == lines.len || lines[i+1] != end) {
            result.push(point(end));
        }
    }
}

// The automatic command checks existing per-line blocks before looking
// for one block spanning the selection. Only explicit block toggles replace
// the selection instead of mapping the existing ranges through the edits.
fn comment_command(text: const u8[:], ranges: const Range[:], cmd: const u8[:], line: const u8[:],
                   open: const u8[:], close: const u8[:], tokens: const u8[:], t: Transaction&) {
    let has_block = open.len > 0 && close.len > 0;
    if (line.len > 0 && !has_block) || (cmd == "toggle_line_comments" && (line.len > 0 || !has_block)) {
        toggle_line_comments(text,ranges,line,t);
        return;
    }
    if cmd == "toggle_block_comments" {
        toggle_block_comments(text,ranges,open,close,t,tokens);
        return;
    }
    var lines: Range[>..] = [];
    split_lines_of_selection(text,ranges,lines);
    if cmd == "toggle_line_comments" {
        toggle_block_comments(text,lines,open,close,t,tokens);
        if t.selection.len > 0 { t.primary = 0; }
        return;
    }

    let left = if has_block { open } else { "/*" };
    let right = if has_block { close } else { "*/" };
    var each: BlockComment[>..] = [];
    var whole: BlockComment[>..] = [];
    if find_block_comments(text,lines,left,right,tokens,each) {
        create_block_comment_transaction(text,lines,left,right,each,true,false,t);
    } else if find_block_comments(text,ranges,left,right,tokens,whole) {
        create_block_comment_transaction(text,ranges,left,right,whole,true,false,t);
    } else if line.len == 0 && has_block {
        create_block_comment_transaction(text,lines,left,right,each,false,false,t);
    } else { toggle_line_comments(text,ranges,line,t); }
}
