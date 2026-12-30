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

fn next_comment_line(text: const u8[:], ranges: const Range[:], lines: SelectedLines&) -> i64, i64, i64 {
    while true {
        let start = selected_line(text,ranges,lines);
        if start < 0 { return -1,-1,-1; }
        let end = lines.limit-get_line_ending(text[start..lines.limit]).len;
        let first = skip_space(text,start,end);
        if first < end { return start,first,end; }
    }
}

// The decision and indentation are shared by all ranges. Walk the
// selected lines twice instead of holding a row table for a whole file.
// Blank lines affect neither the decision nor the change budget.
fn toggle_line_comments(text: const u8[:], ranges: const Range[:], token: const u8[:], t: Transaction&) {
    let leader = if token.len == 0 { "#" } else { token };
    var lines = SelectedLines {};
    var column = text.len;
    var commented = true;
    var margin = 1;
    var count = 0;
    while true {
        let start,first,end = next_comment_line(text,ranges,lines);
        if start < 0 { break; }
        count += 1;
        if t.budget.bytes >= 0 && count > t.budget.edits-t.edits.len {
            t.failure = EditFailure.Changes;
            return;
        }
        column = min(column, scalar_count(text[start..first]));
        let after = first + leader.len;
        if after > end || text[first..after] != leader { commented = false; }
        if after >= end || text[after] != ' ' { margin = 0; }
    }
    if count == 0 { return; }
    var prefix: u8[>..] = [];
    if !commented {
        if !edit_fits(t,count*(leader.len+1)) { return; }
        prefix.append(leader);
        prefix.push(' ');
    }
    lines = SelectedLines {};
    while true {
        let start,first,_ = next_comment_line(text,ranges,lines);
        if start < 0 { break; }
        if commented {
            delete(t,first,first+leader.len+margin);
        } else {
            var p = start;
            for _ in column { p = next_char(text,p); }
            change(t,p,p,prefix);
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

// A block command acts either on the original ranges or on their
// selected lines. RopeSlice::lines yields an empty trailing range at
// each terminating newline, merged with a following selected line.
struct CommentRanges {
    lines: SelectedLines = SelectedLines {},
    index: i64 = 0,
    next: i64 = -2,
    trailing: i64 = -1,
}

fn next_comment_range(text: const u8[:], ranges: const Range[:], split: bool, it: CommentRanges&) -> Range, bool {
    if !split {
        if it.index >= ranges.len { return point(0),false; }
        it.index += 1;
        return ranges[it.index-1],true;
    }
    if it.trailing >= 0 {
        let p = it.trailing;
        it.trailing = -1;
        return point(p),true;
    }
    if it.next == -2 { it.next = selected_line(text,ranges,it.lines); }
    let start = it.next;
    if start < 0 { return point(0),false; }
    let end = it.lines.limit;
    it.next = selected_line(text,ranges,it.lines);
    if end > start && text[end-1] == '\n' && it.next != end { it.trailing = end; }
    return range(start,end),true;
}

fn split_lines_of_selection(text: const u8[:], ranges: const Range[:], result: Range[>..]&) {
    var it = CommentRanges {};
    while true {
        let r,ok = next_comment_range(text,ranges,true,it);
        if !ok { break; }
        result.push(r);
    }
}

fn find_block_comments(text: const u8[:], ranges: const Range[:], left: const u8[:], right: const u8[:],
                       tokens: const u8[:], split: bool) -> bool {
    var it = CommentRanges {};
    var found = false;
    while true {
        let r,ok = next_comment_range(text,ranges,split,it);
        if !ok { break; }
        let part = find_block_comment(text,r,left,right,tokens);
        if part.start >= part.end { continue; }
        if part.open_len == 0 { return false; }
        found = true;
    }
    return found;
}

fn create_block_comment_transaction(text: const u8[:], ranges: const Range[:], left: const u8[:],
                                     right: const u8[:], tokens: const u8[:], split: bool, remove: bool,
                                     select: bool, t: Transaction&) {
    var prefix: u8[>..] = [];
    var suffix: u8[>..] = [];
    prefix.append(left);
    prefix.push(' ');
    suffix.push(' ');
    suffix.append(right);
    var it = CommentRanges {};
    while t.failure == EditFailure.None {
        let r,ok = next_comment_range(text,ranges,split,it);
        if !ok { break; }
        let b = find_block_comment(text,r,left,right,tokens);
        if remove {
            if b.open_len == 0 { continue; }
            var a = b.start + b.open_len;
            var z = b.end - b.close_len;
            if a < z && text[a] == ' ' { a += 1; }
            if a < z && text[z - 1] == ' ' { z -= 1; }
            delete(t, b.start, a);
            delete(t, z, b.end);
        } else {
            if select && t.budget.bytes >= 0 && t.selection.len >= t.budget.selections {
                t.failure = EditFailure.Selection;
                return;
            }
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

fn toggle_block_comments(text: const u8[:], ranges: const Range[:], open: const u8[:], close: const u8[:],
                         t: Transaction&, tokens: const u8[:] = "", split: bool = false) {
    let left = if open.len == 0 { "/*" } else { open };
    let right = if close.len == 0 { "*/" } else { close };
    let remove = find_block_comments(text,ranges,left,right,tokens,split);
    create_block_comment_transaction(text,ranges,left,right,tokens,split,remove,true,t);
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
    if cmd == "toggle_line_comments" {
        toggle_block_comments(text,ranges,open,close,t,tokens,true);
        if t.selection.len > 0 { t.primary = 0; }
        return;
    }

    let left = if has_block { open } else { "/*" };
    let right = if has_block { close } else { "*/" };
    if find_block_comments(text,ranges,left,right,tokens,true) {
        create_block_comment_transaction(text,ranges,left,right,tokens,true,true,false,t);
    } else if find_block_comments(text,ranges,left,right,tokens,false) {
        create_block_comment_transaction(text,ranges,left,right,tokens,false,true,false,t);
    } else if line.len == 0 && has_block {
        create_block_comment_transaction(text,ranges,left,right,tokens,true,false,false,t);
    } else { toggle_line_comments(text,ranges,line,t); }
}
