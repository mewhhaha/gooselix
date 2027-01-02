// Port of helix-core/src/indent.rs and line-editing commands in
// helix-term/src/commands.rs. An indentation style is 0 for tabs or a number
// of spaces. Detection answers -1 if it cannot tell.
namespace hx;

import std;
import stdx.named;
import core.auto_pairs;
import core.chars;
import core.comment;
import core.graphemes;
import core.indent.query;
import core.indent.newlines;
import core.line_ending;
import core.position;
import core.selection;
import core.syntax;
import core.syntax.config;
import core.syntax.layers;
import core.syntax.query;
import core.syntax.transport;
import core.syntax.tree_sitter;
import core.transaction;

const MAX_INDENT = 16;

enum IndentHeuristic { Hybrid, TreeSitter, Simple }

let INDENT_HEURISTICS: Named<IndentHeuristic>[3] = [
    Named { "hybrid", IndentHeuristic.Hybrid }, Named { "tree-sitter", IndentHeuristic.TreeSitter },
    Named { "simple", IndentHeuristic.Simple },
];

// How new lines are indented. A document without a parser is Simple.
struct IndentOptions {
    style: i64,
    tab_width: i64,
    heuristic: IndentHeuristic = IndentHeuristic.Hybrid,
    // Look for the comment tokens of injected languages.
    comments: bool = false,
    revision: i64 = -1,
}

fn indent_unit(style: i64) -> const u8[:] {
    if style == 0 { return "\t"; }
    let spaces: const u8[:] = "                ";
    return spaces[..clamp(style, 1, MAX_INDENT)];
}

fn indent_width(style: i64, tab_width: i64) -> i64 {
    if style == 0 { return max(tab_width, 1); }
    return clamp(style, 1, MAX_INDENT);
}

// Histogram of increases between nonempty lines. A large document or a
// pathological run of whitespace has bounded influence on detection.
fn auto_detect_indent_style(text: const u8[:]) -> i64 {
    var histogram: i64[17] = [0; 17];
    var prev_tabs = false;
    var prev_count = 0;
    var start = 0;
    for _ in 1000 {
        if start >= text.len { break; }
        let line = start;
        start = next_line(text, line);
        if text[line] == '\n' { continue; }
        let tabs = text[line] == '\t';
        if !tabs && text[line] != ' ' {
            prev_tabs = false;
            prev_count = 0;
            continue;
        }
        var p = line;
        while p < start && text[p] == text[line] && p - line <= 256 { p += 1; }
        let n = p - line;
        if n > 256 { continue; }
        while p < start && char_is_whitespace(char_at(text, p)) { p = next_char(text, p); }
        if p < start && text[p] == '\n' { continue; }
        if (tabs == prev_tabs || prev_count == 0) && n > prev_count {
            if tabs { histogram[0] += 1; }
            else if n - prev_count <= MAX_INDENT { histogram[n - prev_count] += 1; }
        }
        prev_tabs = tabs;
        prev_count = n;
    }

    histogram[0] *= 2;
    if histogram[1] > 1 { histogram[1] /= 2; }
    var winner = 0;
    var second = 0;
    for i in 1..histogram.len {
        if histogram[i] >= histogram[winner] {
            second = histogram[winner];
            winner = i;
        } else { second = max(second, histogram[i]); }
    }
    if histogram[winner] > 0 && second * 100 < histogram[winner] * 66 { return winner; }
    return -1;
}

fn indent_size(line: const u8[:], offset: i64, tab_width: i64) -> i64, i64 {
    var bytes = 0;
    var width = 0;
    for c in line {
        if c == '\t' { width += tab_width_at(offset + width, tab_width); }
        else if c == ' ' { width += 1; }
        else { break; }
        bytes += 1;
    }
    return bytes, width;
}

fn indent_level_for_line(line: const u8[:], tab_width: i64, unit_width: i64) -> i64 {
    let _, width = indent_size(line, 0, tab_width);
    return width / max(1, unit_width);
}

fn add_indent_level(base: const u8[:], levels: i64, style: i64, tab_width: i64, out: u8[>..]&) {
    if levels >= 0 {
        out.append(base);
        let unit = indent_unit(style);
        for _ in levels { out.append(unit); }
    } else {
        let p = visual_col(base, base.len, tab_width) + levels * indent_width(style, tab_width);
        out.append(base[..pos_at_visual_col(base, 0, max(0, p), tab_width)]);
    }
}

fn render_indentation(text: const u8[:], value: Indentation, style: i64,
                      tab_width: i64, out: u8[>..]&) {
    var base: u8[>..] = [];
    whitespace_with_same_width(alignment_prefix(text, value), base);
    add_indent_level(base, value.levels, style, tab_width, out);
}

fn treesitter_indent_for_pos(text: const u8[:], pos: i64, newline: bool, o: IndentOptions, out: u8[>..]&) -> bool {
    var tree = IndentTree { revision: o.revision, .. };
    if !load_indent_tree(tree, text, pos) || !query_indents_at(tree, text, pos, newline) { return false; }
    let result = containment_accounting(tree, text, pos, newline, o.tab_width, indent_width(o.style, o.tab_width));
    render_indentation(text, result, o.style, o.tab_width, out);
    true
}

// Compare the hypothetical line with up to four preceding nonblank lines
// at the same alignment. This retains deliberate local indentation even
// when an incomplete syntax tree differs from the intended program.
fn query_newline_in(tree: IndentTree&, text: const u8[:], pos: i64, o: IndentOptions, out: u8[>..]&) -> bool {
    if o.heuristic == IndentHeuristic.Simple || !load_indent_tree(tree, text, pos) { return false; }
    // indent_for_newline enters the query engine only when the host has
    // an indent query, even for an injected language with its own query.
    // Markdown code fences, for example, use the simple fallback.
    if tree.active > 0 {
        var root: u8[>..] = [];
        if !ts::read_query(syntax::language_name(ts::active), ts::Kind.Indents, root) { return false; }
    }
    let unit = indent_width(o.style, o.tab_width);
    let _ = seek_line(text, tree.line, pos, tree.revision);
    var line = tree.line;
    let target, found = split_indentation(tree, text, line, pos, 0, o.tab_width, unit);
    if !found { return false; }
    var attempts = if o.heuristic == IndentHeuristic.Hybrid { 0 } else { 4 };
    while attempts < 4 {
        let first = skip_space(text, line.start, line.end);
        if first < line.end {
            attempts += 1;
            if select_indent_layer(tree, text, first) {
                let baseline, ok = split_indentation(tree, text, line, first, attempts, o.tab_width, unit);
                if ok && (target.anchor < 0) == (baseline.anchor < 0) &&
                   alignment_prefix(text, target) == alignment_prefix(text, baseline) {
                    add_indent_level(text[line.start..first], target.levels-baseline.levels, o.style, o.tab_width, out);
                    return true;
                }
            }
        }
        if line.start == 0 { break; }
        let _ = seek_line(text, line, line.start-1, tree.revision);
    }
    render_indentation(text, target, o.style, o.tab_width, out);
    true
}

// The levels of a line for a new line next to it.
fn copy_indent(line: const u8[:], o: IndentOptions, out: u8[>..]&) {
    add_indent_level("", indent_level_for_line(line, o.tab_width, indent_width(o.style, o.tab_width)),
                     o.style, o.tab_width, out);
}

// The indentation after splitting `line` at `pos`.
fn indent_newline_in(tree: IndentTree&, text: const u8[:], pos: i64, line: const u8[:],
                     o: IndentOptions, out: u8[>..]&) {
    if !query_newline_in(tree, text, pos, o, out) { copy_indent(line, o, out); }
}

// I and A indent an empty line as if it were new. The width of the line,
// which a simple indent would copy, is zero.
fn indent_for_empty_line(text: const u8[:], start: i64, o: IndentOptions, out: u8[>..]&) {
    var tree = IndentTree { revision: o.revision, .. };
    let _ = query_newline_in(tree, text, start, o, out);
}

struct DedentCursor { line: LineCursor = LineCursor {}, pos: i64 = 0, width: i64 = 0 }

// Remove one partial or complete indent on Backspace, but never cross
// non-whitespace content or consume the tab preceding a run of spaces.
fn dedent_at(text: const u8[:], pos: i64, style: i64, tab_width: i64,
             state: DedentCursor&, revision: i64 = -1) -> i64 {
    if pos <= 0 || (text[pos-1] != ' ' && text[pos-1] != '\t') { return -1; }
    if seek_line(text, state.line, pos, revision) || pos < state.pos {
        state.pos = state.line.start;
        state.width = 0;
    }
    if state.width < 0 { return -1; }
    for ch in text[state.pos..pos] {
        if ch == '\t' { state.width += tab_width; }
        else if ch == ' ' { state.width += 1; }
        else { state.pos = pos; state.width = -1; return -1; }
    }
    state.pos = pos;
    if text[pos - 1] == '\t' { return pos - 1; }
    let unit = indent_width(style, tab_width);
    var n = state.width % unit;
    if n == 0 { n = unit; }
    var p = pos;
    while n > 0 && p > state.line.start && text[p - 1] == ' ' { p -= 1; n -= 1; }
    return p;
}

fn dedent(text: const u8[:], pos: i64, style: i64, tab_width: i64) -> i64 {
    var state = DedentCursor {};
    return dedent_at(text, pos, style, tab_width, state);
}

fn insert_tab(text: const u8[:], ranges: const Range[:], count: i64, style: i64, t: Transaction&,
              aligned: bool = false) {
    if count <= 0 { return; }
    let unit = indent_unit(style);
    // Rust aligns to the scalar column, including combining marks. Keep
    // the column up to the previous cursor so one long line is read once.
    var previous = 0;
    var column = 0;
    for r in ranges {
        let pos = cursor(text, r, aligned);
        if style != 0 {
            if pos < previous { previous = 0; column = 0; }
            let start = previous+line_start(text[previous..], pos-previous);
            if start != previous { column = 0; }
            column += scalar_count(text[start..pos]);
            previous = pos;
        }
        let n = unit.len*count-column%unit.len;
        if !edit_fits(t, n) { return; }
        let a = t.data.len;
        t.data.resize(a+n, unit[0]);
        change_from(t, pos, pos, a);
    }
}

fn indent_lines(text: const u8[:], ranges: const Range[:], delta: i64,
                style: i64, tab_width: i64, t: Transaction&) {
    if delta == 0 { return; }
    var lines = SelectedLines {};
    let unit = indent_unit(style);
    while t.failure == EditFailure.None {
        let start = selected_line(text, ranges, lines);
        if start < 0 { break; }
        if delta > 0 {
            let end = line_end(text, start);
            let first = skip_space(text, start, end);
            if first == end { continue; }
            let offset = if style == 0 { 0 } else { scalar_count(text[start..first]) % unit.len };
            let n = unit.len*delta-offset;
            if !edit_fits(t, n) { return; }
            let a = t.data.len;
            t.data.resize(a+n, unit[0]);
            change_from(t, start, start, a);
        } else {
            let target = -delta * indent_width(style, tab_width);
            var col = 0;
            var p = start;
            while p < text.len && col < target {
                if text[p] == ' ' { col += 1; }
                else if text[p] == '\t' { col += tab_width_at(col, tab_width); }
                else { break; }
                p += 1;
            }
            delete(t, start, p);
        }
    }
}

// Resolve at the leader itself. The cursor may be in an injected markup
// or comment language whose own configuration has no comment token.
fn continued_comment_in(tree: IndentTree&, text: const u8[:], start: i64,
                        tokens: const u8[:], injections: bool) -> const u8[:], bool {
    let outer, found = comment_match(text, start, tokens);
    if !injections || ts::active < 0 { return outer, found; }
    let end = line_end(text, start);
    let first = skip_space(text, start, end);
    if first >= end || !prepare_indent_layers(tree, text, first) { return outer, found; }
    var layer = layer_at(text, first, first);
    while layer > 0 {
        let token, matched = comment_match(text, start, syntax::language(layer_map.layers[layer].language).comment_tokens);
        if matched { return text[first..first+token.len], true; }
        layer = layer_map.layers[layer].parent;
    }
    return outer, found;
}


// Each new cursor is expressed relative to the old document and then
// shifted by the cumulative effect of earlier cursors. The local shift
// can be negative when more trailing whitespace is removed than inserted.
fn insert_newline(text: const u8[:], ranges: const Range[:], line_ending: const u8[:], comment_tokens: const u8[:],
                  pairs: const Pair[:], o: IndentOptions, t: Transaction&, aligned: bool = false) {
    let unit = indent_unit(o.style);
    var tree = IndentTree { revision: o.revision, .. };
    var last_pos = 0;
    var insertion: u8[>..] = [];
    var indent: u8[>..] = [];
    var line = LineCursor {};
    var first = 0;
    var token_len = -1;
    var has_comment = false;
    var has_indent = false;
    for r in ranges {
        insertion.clear();
        let pos = cursor(text, r, aligned);
        if seek_line(text, line, pos, o.revision) {
            first = skip_space(text, line.start, line.end);
            token_len = -1;
            has_indent = false;
        }
        let start = line.start;
        var from = start;
        var to = start;
        insertion.append(line_ending);
        var local = insertion.len;
        if pos > first {
            from = trim_space_end(text, max(start, last_pos), pos);
            to = pos;
            last_pos = pos;
            if token_len < 0 {
                let token, matched = continued_comment_in(tree, text, start, comment_tokens, o.comments);
                token_len = token.len;
                has_comment = matched;
            }
            if has_comment {
                insertion.append(text[start..first+token_len]);
                insertion.push(' ');
                local = insertion.len;
            } else {
                // Query-based indentation depends on the exact byte of the
                // split. Simple indentation depends only on the line.
                if !has_indent {
                    indent.clear();
                    indent_newline_in(tree, text, pos, text[start..line.end], o, indent);
                    has_indent = o.heuristic == IndentHeuristic.Simple;
                }
                insertion.append(indent);
                if between_auto_pair(text, pos, pairs) {
                    if !edit_fits(t, insertion.len+unit.len+line_ending.len+indent.len, 1) { return; }
                    insertion.append(unit);
                    local = insertion.len;
                    insertion.append(line_ending);
                    insertion.append(indent);
                } else { local = insertion.len; }
            }
        }
        if !edit_fits(t, insertion.len, 1) { return; }
        let shift = t.offset + local - (to - from);
        let anchor = if pos > r.anchor { r.anchor + t.offset } else { r.anchor + shift };
        t.selection.push(range(anchor, r.head + shift));
        change(t, from, to, insertion);
    }
    resolve_newlines(text, ranges, t, aligned);
}

fn open_lines(text: const u8[:], ranges: const Range[:], below: bool, count: i64, line_ending: const u8[:],
              comment_tokens: const u8[:], o: IndentOptions, t: Transaction&) {
    var insertion: u8[>..] = [];
    var prefix: u8[>..] = [];
    var tree = IndentTree { revision: o.revision, .. };
    var line = LineCursor {};
    for r in ranges {
        insertion.clear();
        // Only the line containing the last byte matters here.
        let pos = if below { max(0, hi(r)-1) } else { lo(r) };
        let changed = seek_line(text, line, pos, o.revision);
        let start = line.start;
        let end = line.end;
        let at_top = !below && start == 0;
        let change_pos = if below { end } else if at_top { 0 } else { prev_grapheme(text, start) };
        if changed {
            prefix.clear();
            let first = skip_space(text, start, end);
            let token, matched = continued_comment_in(tree, text, start, comment_tokens, o.comments);
            if matched {
                format(prefix, text[start..first], token, " ");
            } else if below {
                indent_newline_in(tree, text, end, text[start..end], o, prefix);
            } else if !query_newline_in(tree, text, change_pos, o, prefix) {
                if tree.ready || o.heuristic == IndentHeuristic.Simple { copy_indent(text[start..end], o, prefix); }
                else {
                    let closes = first < end && contains("}])", text[first]);
                    add_indent_level(text[start..first], if closes { 1 } else { 0 }, o.style, o.tab_width, prefix);
                }
            }
        }

        let width = line_ending.len+prefix.len;
        if !edit_fits(t, count*width, count) { return; }
        if !at_top { insertion.append(line_ending); }
        insertion.append(prefix);
        var target = change_pos+t.offset+insertion.len;
        if at_top { insertion.append(line_ending); }
        let a = t.data.len;
        repeat_bytes(t.data, insertion, count);
        for _ in count {
            t.selection.push(point(target));
            target += width;
        }
        change_from(t, change_pos, change_pos, a);
    }
}
