// Stream one NUL-terminated result per case from tests/core_parity.py.
// Newlines and tabs in document bodies are preserved as input data.
import os;
import binary;
import core.line_ending;
import core.search;
import core.search.matcher;
import core.search.compiler;
import core.selection;
import core.movement;
import core.position;
import core.graphemes;
import core.wrap;
import core.increment;
import core.case_conversion;
import core.indent;
import core.auto_pairs;
import core.comment;
import core.transaction;
import core.textobject;
import core.match_brackets;
import core.object;
import core.snippets.active;

fn number(raw: const u8[:]) -> i64 {
    let n, ok = parse_int(raw);
    assert(ok);
    return n;
}

fn regex(pattern: const u8[:], text: const u8[:], crlf: bool, out: u8[>..]&) {
    var p = hxre::Program {};
    var m = hxre::Machine {};
    var err: u8[>..] = [];
    if !hxre::compile(p, pattern, false, crlf, err) { out.append("!"); return; }
    var it = hxre::Iter {};
    while true {
        let hit = hxre::next_match(p, m, text, it, text.len, true);
        if hit.start < 0 { break; }
        format(out, hit.start, ",", hit.end);
        if p.groups.len > 1 {
            hxre::capture_slots(m, hit.trail, p.groups.len);
            for i in 1..p.groups.len { format(out, ":", m.slots[i*2], ",", m.slots[i*2+1]); }
        }
        out.push(';');
    }
}

// Report whether the parser or the program size rejects an expression.
fn regex_error(pattern: const u8[:], crlf: bool, out: u8[>..]&) {
    var p = hxre::Program {};
    var err: u8[>..] = [];
    if !hxre::compile(p, pattern, false, crlf, err) { out.append(if p.size_error { "size" } else { "parse" }); }
}

let WORDS = [hx::Words.Word, hx::Words.Long, hx::Words.Sub];

// Groups of four directions and endpoints for normal, long and subwords,
// followed by horizontal, vertical and paragraph moves / extensions.
fn movement(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let aa, tail, _ = split_once(data, ',');
    let bb, cc, _ = split_once(tail, ',');
    let r = hx::range(number(aa), number(bb));
    let n = number(cc);
    var result = hx::point(0);
    if op < 12 { result = hx::move_word(text, r, n, op%4 < 2, op%2 == 1, WORDS[op/4], false); }
    else {
        let delta = if op%4 < 2 { n } else { -n };
        let extend = op%2 == 1;
        if op < 16 { result = hx::move_horizontally(text, r, delta, extend); }
        else if op < 20 {
            result = hx::move_vertically(text, r, delta, extend, 4);
            hx::invalidate_lines();
            hx::index_lines(text, 1);
            let indexed = hx::move_vertically(text, r, delta, extend, 4, 1);
            assert(indexed == result);
        }
        else { result = hx::move_paragraph(text, r, delta, extend); }
    }
    format(out, result.anchor, ",", result.head);
}

fn object(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let aa, tail, _ = split_once(data, ',');
    let bb, cc, _ = split_once(tail, ',');
    let r = hx::range(number(aa), number(bb));
    let n = number(cc);
    let around = op%2 == 1;
    let pairs = ['(', '[', '{', '<', 0x00ab, '"', '\'', '|', -1];
    let result = if op < 4 { hx::textobject_word(text, r, around, op >= 2) }
                 else if op < 6 { hx::textobject_paragraph(text, r, around, n) }
                 else { hx::textobject_pair(text, r, pairs[op/2-3], around, n) };
    format(out, result.anchor, ",", result.head);
}

// Grapheme widths, then each way to turn an offset into coordinates and back.
fn positions(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let first, second, _ = split_once(data, ',');
    let a = number(first);
    let b = number(second);
    if op == 0 {
        var p = 0;
        var col = 0;
        while p < text.len {
            let next = hx::next_grapheme(text, p, true);
            let width = hx::grapheme_width(text, p, col, 4, next);
            format(out, p, ":", width, ",");
            col += width;
            p = next;
        }
    } else if op == 1 {
        let pos = hx::coords_at_pos(text, a);
        let visual = hx::visual_coords_at_pos(text, a, 4);
        format(out, pos.row, ",", pos.col, ",", visual.row, ",", visual.col);
    } else if op < 4 {
        format(out, hx::pos_at_coords(text, hx::Position { row: a, col: b }, op == 3));
    } else if op == 4 {
        format(out, hx::pos_at_visual_coords(text, hx::Position { row: a, col: b }, 4));
    } else {
        let pos = hx::traverse(hx::Position { row: a, col: b }, text);
        format(out, pos.row, ",", pos.col, ",", hx::end_without_line_ending(text), ",",
               hx::auto_detect_line_ending(text).len);
    }
}

// The same operations on many cursors take shared scans. Each range must
// end up where it would on its own, before overlapping ranges merge.
fn batches(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let first, tail, _ = split_once(data, ',');
    let n = number(first);
    var ranges: hx::Range[>..] = [];
    var primary = ranges_from(tail, ranges);
    hx::ensure_invariants(text, ranges, primary);
    let extend = op%2 == 1;
    if op < 12 { hx::move_words(text, ranges, n, op%4 < 2, extend, WORDS[op/4], false); }
    else if op < 24 { hx::move_words(text, ranges, n, op%4 < 2, extend, WORDS[op/4-3], true); }
    else if op < 28 { hx::move_ranges_horizontally(text, ranges, if op%4 < 2 { n } else { -n }, extend); }
    else if op < 32 { hx::move_paragraphs(text, ranges, if op%4 < 2 { n } else { -n }, extend); }
    else if op < 36 { hx::textobject_words(text, ranges, extend, op >= 34); }
    else if op < 38 { hx::textobject_paragraphs(text, ranges, extend, n); }
    else if op < 40 { hx::match_brackets_plaintext(text, ranges, extend); }
    else {
        let ch = ['(', '[', '{', '<', 0x00ab, '"', '\'', '|', -1][(op-40)/3];
        let mode = (op-40)%3;
        if mode < 2 { hx::textobject_pairs(text, ranges, ch, mode == 1, n); }
        else {
            var positions: i64[>..] = [];
            out.append(hx::surround_positions(text, ranges, ch, n, positions, false));
            for pos in positions { format(out, ";", pos); }
            return;
        }
    }
    for r in ranges { format(out, ";", r.anchor, ",", r.head); }
}

fn ranges_from(data: const u8[:], ranges: hx::Range[>..]&) -> i64 {
    let index, tail, _ = split_once(data, ',');
    var primary = number(index);
    for pair in split(tail, ';') {
        let aa, bb, _ = split_once(pair, ',');
        ranges.push(hx::range(number(aa), number(bb)));
    }
    hx::normalize(ranges, primary);
    return primary;
}

fn selection(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    var ranges: hx::Range[>..] = [];
    var primary = ranges_from(data, ranges);
    if op == 1 { hx::merge_ranges(ranges, primary); }
    else if op == 2 { hx::merge_consecutive_ranges(ranges, primary); }
    else if op == 3 { hx::ensure_invariants(text, ranges, primary); }
    else if op == 4 { hx::split_on_newline(text, ranges, primary); }
    format(out, primary);
    for r in ranges { format(out, ";", r.anchor, ",", r.head); }
}

fn comments(op: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    var ranges: hx::Range[>..] = [];
    var primary = ranges_from(data, ranges);
    hx::ensure_invariants(text, ranges, primary);
    if op == 0 {
        var lines: hx::Range[>..] = [];
        hx::split_lines_of_selection(text, ranges, lines);
        for r in lines { format(out, ";", r.anchor, ",", r.head); }
        return;
    }
    var t = hx::Transaction {};
    if op == 1 { hx::toggle_line_comments(text, ranges, "//", t); }
    else if op == 2 { hx::toggle_line_comments(text, ranges, "§", t); }
    else { hx::toggle_block_comments(text, ranges, "/*\xff*/\xff/**\xff*/\xff<!--\xff-->\xff", t); }
    assert(hx::prepare(t, text.len));
    for r in t.selection { format(out, ";", r.anchor, ",", r.head); }
    out.push(':');
    var buffer: u8[>..] = [];
    buffer.append(text);
    hx::apply_text(buffer, t);
    out.append(buffer);
}

fn pairs(ch: i64, data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let a, b, _ = split_once(data, ',');
    let r = hx::range(number(a), number(b));
    var t = hx::Transaction {};
    if ch == 0 {
        let remove, new_r, ok = hx::auto_pair_delete(text, r);
        if !ok { return; }
        hx::delete(t, remove.anchor, remove.head);
        t.selection.push(new_r);
    } else {
        var inserted: u8[>..] = [];
        let new_r, ok = hx::auto_pair_insert(text, r, ch, inserted);
        if !ok { return; }
        let pos = hx::cursor(text, r);
        hx::change(t, pos, pos, inserted);
        t.selection.push(new_r);
    }
    var buffer: u8[>..] = [];
    buffer.append(text);
    var ranges: hx::Range[>..] = [r];
    var primary = 0;
    assert(hx::prepare(t, text.len));
    hx::apply_changes(buffer, ranges, primary, t);
    format(out, ranges[0].anchor, ",", ranges[0].head, ":", buffer);
}

fn edit_list(t: const hx::Transaction&, out: u8[>..]&) {
    for op in t.edits { format(out, op.start, ":", op.end, ":", t.data[op.a..op.b], ";"); }
}

// Map positions and selections through edits which may arrive out of order.
// Byte 1 separates the document and each inserted text.
fn edits(data: const u8[:], text: const u8[:], out: u8[>..]&) {
    let list, tail, _ = split_once(data, '|');
    let places, selected, _ = split_once(tail, '|');
    let doc, inserted, _ = split_once(text, 1);
    var rest = inserted;
    var t = hx::Transaction {};
    for edit in split(list, ';') {
        if edit.len == 0 { continue; }
        let a, b, _ = split_once(edit, ':');
        let insert, next, _ = split_once(rest, 1);
        rest = next;
        hx::change(t, number(a), number(b), insert);
    }
    assert(hx::prepare(t, doc.len));
    edit_list(t, out);
    for assoc in [hx::Assoc.Before, hx::Assoc.After, hx::Assoc.AfterSticky,
                  hx::Assoc.BeforeSticky, hx::Assoc.BeforeWord, hx::Assoc.AfterWord] {
        var m = hx::Mapping {};
        out.push('/');
        for place in split(places, ',') {
            if place.len > 0 { format(out, hx::map_endpoint(doc, t, m, number(place), assoc), ","); }
        }
    }
    var buffer: u8[>..] = [];
    buffer.append(doc);
    var ranges: hx::Range[>..] = [];
    var primary = ranges_from(selected, ranges);
    hx::ensure_invariants(doc, ranges, primary);
    hx::apply_changes(buffer, ranges, primary, t);
    format(out, "/", primary);
    for r in ranges { format(out, ";", r.anchor, ",", r.head); }
    var inverse = hx::Transaction {};
    hx::invert(doc, t, inverse);
    assert(hx::prepare(inverse, buffer.len));
    format(out, "/", buffer, "/");
    edit_list(inverse, out);
}

// Insert, edit and step through one snippet. An operation applies to the
// document and the selections left by the previous one.
struct Session { primary: i64 = 0 }

fn show_ranges(ranges: const hx::Range[:], primary: i64, out: u8[>..]&) {
    format(out, primary);
    for r in ranges { format(out, ";", hx::lo(r), ",", hx::hi(r)); }
    out.push('/');
}

fn session_edit(s: Session&, doc: u8[>..]&, ranges: hx::Range[>..]&, active: snippet::Active&, t: hx::Transaction&) {
    assert(hx::prepare(t, doc.len));
    if t.edits.len > 0 && snippet::running(active) {
        var changes: diff::Change[>..] = [];
        for e in t.edits { changes.push(diff::Change { e.start, e.end, e.a, e.b }); }
        snippet::map_changes(active, doc.len, changes, t.data);
    }
    hx::map_ranges(doc, t, ranges[..]);
    hx::normalize(ranges, s.primary);
    hx::apply_text(doc, t);
}

fn insert_snippet(s: Session&, source: const u8[:], doc: u8[>..]&, ranges: hx::Range[>..]&, active: snippet::Active&) {
    var inserted = snippet::Active {};
    var t = hx::Transaction {};
    for r in ranges {
        let at = hx::lo(r);
        let start = hx::line_start(doc, at);
        var content = start;
        while content < at && doc[content] == ' ' { content++; }
        var rendered = snippet::Rendered {};
        assert(snippet::render(source, snippet::Context { indent: doc[start..content], at_newline: content == at, .. }, rendered));
        snippet::insert(inserted, rendered, at+t.offset);
        hx::change(t, at, hx::hi(r), rendered.text);
    }
    snippet::activate(inserted);
    session_edit(s, doc, ranges, active, t);
    snippet::insert_subsnippet(active, inserted);
    s.primary = snippet::initial_primary(inserted, s.primary);
    ranges.clear();
    snippet::selections(active, ranges);
    hx::normalize(ranges, s.primary);
}

fn step_snippet(s: Session&, forward: bool, ranges: hx::Range[>..]&, active: snippet::Active&) {
    if !snippet::advance(active, forward) { snippet::clear(active); return; }
    s.primary = snippet::primary(active, ranges[s.primary].head);
    ranges.clear();
    snippet::selections(active, ranges);
    hx::normalize(ranges, s.primary);
}

fn sessions(starts: const u8[:], text: const u8[:], out: u8[>..]&) {
    let original, operations, _ = split_once(text, 1);
    var doc: u8[>..] = [];
    doc.append(original);
    var ranges: hx::Range[>..] = [];
    for start in split(starts, ',') { ranges.push(hx::point(number(start))); }
    var s = Session {};
    var active = snippet::Active {};
    for op in split(operations, 1) {
        let arg = op[1..];
        var t = hx::Transaction {};
        if op[0] == 'I' { insert_snippet(s, arg, doc, ranges, active); }
        else if !snippet::running(active) { break; }
        else if op[0] == 'N' || op[0] == 'P' { step_snippet(s, op[0] == 'N', ranges, active); }
        else if op[0] == 'T' { for r in ranges { hx::change(t, r.head, r.head, arg); } }
        else if op[0] == 'D' {
            var stops: hx::Range[>..] = [];
            snippet::selections(active, stops);
            for stop in stops { hx::delete(t, stop.anchor, stop.head); }
        } else {
            let first, rest, _ = split_once(arg, ',');
            let size, insert, _ = split_once(rest, ',');
            let at = number(first)%(doc.len+1);
            hx::change(t, at, min(doc.len, at+number(size)), insert);
        }
        if t.edits.len > 0 { session_edit(s, doc, ranges, active, t); }
        show_ranges(ranges, s.primary, out);
        if snippet::running(active) && !snippet::valid_selection(active, ranges) { snippet::clear(active); }
        if !snippet::running(active) { out.push('!'); }
    }
    out.append(doc);
}

fn main() {
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    var results: u8[>..] = [];
    read_stdin(input);
    if input == "properties" {
        assert(hx::unicode_attrs(-1) == 0 && hx::unicode_attrs(0x110000) == 0);
        for ch in 0x110000 { binary::write_u32le(results, hx::unicode_attrs(ch) as u32); }
        write_stdout(results);
        return;
    }
    for line in split(input, '\0') {
        if line.len == 0 { continue; }
        out.clear();
        let kind, num, _ = split_once(line, '\t');
        let nn, rest, _ = split_once(num, '\t');
        let n = number(nn);
        if kind == "W" { hx::reflow_hard_wrap(rest, n, out); }
        else if kind == "I" {
            let _ = hx::increment(rest, n, out);
        } else if kind == "E" {
            regex_error(rest, n != 0, out);
        } else if kind == "D" {
            format(out, hx::auto_detect_indent_style(rest));
        } else if kind == "K" {
            if n == 0 { hx::to_pascal_case(rest, out); }
            else if n == 1 { hx::to_camel_case(rest, out); }
            else if n == 2 { hx::to_lower_case(rest, out); }
            else { hx::to_upper_case(rest, out); }
        }
        else {
            let code, text, _ = split_once(rest, '\t');
            if kind == "M" { movement(n, code, text, out); }
            else if kind == "O" { object(n, code, text, out); }
            else if kind == "Q" { positions(n, code, text, out); }
            else if kind == "B" { batches(n, code, text, out); }
            else if kind == "T" { edits(code, text, out); }
            else if kind == "N" { sessions(code, text, out); }
            else if kind == "S" { selection(n, code, text, out); }
            else if kind == "C" { comments(n, code, text, out); }
            else if kind == "P" { pairs(n, code, text, out); }
            else { assert(kind == "R"); regex(code, text, n != 0, out); }
        }
        results.append(out);
        results.push(0);
    }
    write_stdout(results);
}
