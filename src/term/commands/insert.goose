// helix-term/src/commands.rs -- insert mode and the insert submodule.
namespace editor;
import std;
import core.auto_pairs;
import core.chars;
import core.comment;
import core.graphemes;
import core.history;
import core.indent;
import core.line_ending;
import core.movement;
import core.position;
import core.selection;
import core.transaction;
import core.syntax.transport;
import core.unicode_tables;
import view.document;
import view.editor;

fn shifted(r: hx::Range, delta: i64) -> hx::Range {
    return hx::range(max(0, r.anchor+delta), max(0, r.head+delta));
}

// A skipped closer can reach one grapheme into the next selection.
// Helix computes the resulting endpoint in Unicode scalars, even when
// the next cursor inserts at that very boundary. Replace that many old
// scalars with the new prefix before converting the endpoint back to bytes.
fn after_pair_skip(text: const u8[:], end: i64, pos: i64, offset: i64, inserted: const u8[:]) -> i64 {
    var past = end-offset;
    var at = 0;
    while past > pos && at < inserted.len {
        past = hx::prev_char(text, past);
        at = hx::next_char(inserted, at);
    }
    return past+offset+at;
}

fn ordinary_insert(r: hx::Range, pos: i64, size: i64) -> hx::Range {
    if r.head > r.anchor && r.anchor < pos { return hx::range(r.anchor, r.head+size); }
    return shifted(r, size);
}

// The insertion point can move when the new scalar changes a nearby
// grapheme boundary. In particular flag pairs can regroup as a unit.
fn stable_target(text: const u8[:], pos: i64, attrs: i64, target: i64) -> bool {
    let prev = hx::char_before(text, pos);
    if prev >= 128 {
        let left = hx::grapheme_attrs(prev);
        if (left&15) == ucd::GCB_PREPEND || ((left&15) == ucd::GCB_ZWJ && (attrs&64) != 0) ||
           (((attrs>>4)&3) == ucd::INCB_CONSONANT && hx::indic_conjunct_before(text, pos)) { return false; }
    }
    if target >= 128 {
        let right = hx::grapheme_attrs(target);
        let gc = right&15;
        if gc == ucd::GCB_EXTEND || gc == ucd::GCB_ZWJ || gc == ucd::GCB_SPACINGMARK ||
           (gc == ucd::GCB_REGIONAL_INDICATOR && (attrs&15) == gc) ||
           ((right&64) != 0 && (attrs&15) == ucd::GCB_ZWJ && hx::pictograph_before(text, pos)) ||
           (((right>>4)&3) == ucd::INCB_CONSONANT && ((attrs>>4)&3) == ucd::INCB_LINKER) { return false; }
    }
    return true;
}

// An interactive command inserts the same key many times. Collapse a
// run when every cursor keeps the same target. In particular, n opening
// delimiters nest n pairs, and consecutive quotes skip every second one.
// A paired space, existing closer or new grapheme boundary can change
// the target. Apply that step individually and reconsider the remainder.
fn insert_run(e: Editor&, ch: i64, n: i64&, dot: bool = false) -> bool {
    let text = near_text(e);
    let may_pair = e.config.auto_pairs && hx::pair_key(ch, e.config.pairs);
    let lang = e.docs[e.doc].language;
    let dynamic = lang >= 0 && may_pair && ts::available(lang);
    let pair, found = hx::auto_pair_for(ch, e.pairs);
    if found && pair.close == ch && e.ranges.len == 1 {
        // A wide forward selection ending at EOF cannot move beyond
        // its final closer. A run of those keys therefore has no effect.
        var current = e.ranges[0];
        while n > 0 && hx::char_at(text, hx::cursor(text, current, true)) == ch {
            let next = hx::skip_auto_pair(text, current, true);
            if next == current { e.ranges[0] = current; return true; }
            if dynamic { return false; }
            current = next;
            n -= 1;
        }
        e.ranges[0] = current;
        if n == 0 { return true; }
        if n == 1 { return false; }
    }
    var unit: u8[>..] = [];
    push_utf8(unit, ch);
    let bytes = unit.len*n;
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    // Each key either consumes an existing closer or adds a scalar.
    // Even in the former case at most the original document can be skipped.
    if !hx::edit_fits(t, max(0, bytes-(if may_pair { hx::live.size } else { 0 }))) {
        let _ = edit_failure(e, t.failure);
        return true;
    }
    let attrs = hx::grapheme_attrs(ch);
    // A delimiter can change the language at the primary selection.
    if dynamic || (found && (attrs&15) != ucd::GCB_OTHER) { return false; }
    let symmetric = found && pair.open == pair.close;
    var closer: u8[>..] = [];
    if found && pair.open == ch { push_utf8(closer, pair.close); }
    // Decide every cursor before allocating a large run. A later one
    // might need a single step first, for example to skip a closer.
    var tails: i64[>..] = [];
    var total = 0;
    for r in e.ranges {
        let pos = hx::cursor(text, r, true);
        let target = hx::char_at(text, pos);
        if !stable_target(text, pos, attrs, target) { return false; }
        if found && pair.close == ch && target == ch { return false; }
        if !found && hx::char_is_space(ch) && hx::between_auto_pair(text, pos, e.pairs, true) { return false; }
        let paired = found && ch == pair.open && hx::should_close(text, pos, pair);
        if symmetric && !paired && !hx::char_is_alphabetic(target) && !hx::char_is_numeric(target) &&
           !hx::char_is_alphabetic(ch) && !hx::char_is_numeric(ch) { return false; }
        // An empty cursor at EOF becomes a forward selection over the
        // new closer. Dot must re-enter Insert to turn it around or
        // append a newline. A lone quote in Insert is the exception,
        // because the next key skips that quote and restores the point.
        if dot && paired && r.anchor == r.head &&
           (!symmetric || e.restore_cursor || e.ranges.len > 1) { return false; }
        if paired && ((hx::grapheme_attrs(pair.close)&15) != ucd::GCB_OTHER ||
                      hx::char_is_alphabetic(pair.close) || hx::char_is_numeric(pair.close)) { return false; }
        let copies = if !paired { 0 } else if symmetric { n%2 } else { n };
        tails.push(copies);
        total += bytes+copies*closer.len;
    }
    if !hx::edit_fits(t, total, e.ranges.len) {
        let _ = edit_failure(e, t.failure);
        return true;
    }
    for r, i in e.ranges {
        let pos = hx::cursor(text, r, true);
        let copies = tails[i];
        let first = t.data.len;
        hx::repeat_bytes(t.data, unit, n);
        var next = r;
        if copies > 0 {
            hx::repeat_bytes(t.data, closer, copies);
            next = hx::inserted_auto_pair(text, r, bytes, bytes+closer.len, pos, true);
            if r.head < r.anchor && !hx::is_single_grapheme(text, r, true) {
                next.anchor += (copies-1)*closer.len;
            }
        } else { next = ordinary_insert(r, pos, bytes); }
        t.selection.push(shifted(next, t.offset));
        hx::change_from(t, pos, pos, first);
    }
    let _ = apply(e, t);
    return true;
}

fn insert_char(e: Editor&, ch: i64, n: i64 = 1) {
    var remaining = n;
    while remaining > 0 {
        refresh_pairs(e, ch);
        if remaining > 1 && insert_run(e, ch, remaining) { return; }
        if !insert_one(e, ch) { return; }
        remaining -= 1;
    }
}

// A letter and those that wait behind it.
fn insert_typed(e: Editor&, ch: i64) {
    if e.typed_ahead.len > 0 && insert_letters(e, ch) {
        e.last_insert.append(e.typed_ahead);
        return;
    }
    e.typed_ahead.clear();
    insert_char(e, ch);
}

// One edit for several letters. False without an edit if the first one could
// change the grapheme at a cursor or if they do not fit.
fn insert_letters(e: Editor&, ch: i64) -> bool {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    let size = e.typed_ahead.len+1;
    if !hx::edit_fits(t, size*e.ranges.len, e.ranges.len) { return false; }
    let attrs = hx::grapheme_attrs(ch);
    for r in e.ranges {
        let text, base = text_around(e, r);
        let at = hx::cursor(text, shifted(r, -base), true);
        if !stable_target(text, at, attrs, hx::char_at(text, at)) { return false; }
        let first = t.data.len;
        t.data.push(ch as! u8);
        t.data.append(e.typed_ahead);
        t.selection.push(shifted(ordinary_insert(r, base+at, size), t.offset));
        hx::change_from(t, base+at, base+at, first);
    }
    apply(e, t)
}

// As in Transaction::change_by_and_with_selection, first map the selection
// through its own edit, then account for earlier cursors' changes.
fn insert_one(e: Editor&, ch: i64) -> bool {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    var inserted: u8[>..] = [];
    var skipped = false;
    for r in e.ranges {
        inserted.clear();
        let text, base = text_around(e, r);
        let near = shifted(r, -base);
        let at = hx::cursor(text, near, true);
        let pos = base+at;
        let pair, handled = hx::auto_pair_insert(text, near, ch, inserted, e.pairs, at);
        var next = shifted(pair, base);
        if !handled {
            push_utf8(inserted, ch);
            next = ordinary_insert(r, pos, inserted.len);
        }
        if skipped && inserted.len > 0 {
            let prev .= t.selection[t.selection.len-1];
            prev.anchor = base+after_pair_skip(text, prev.anchor-base, at, t.offset, inserted);
            prev.head = base+after_pair_skip(text, prev.head-base, at, t.offset, inserted);
        }
        skipped = inserted.len == 0;
        t.selection.push(shifted(next, t.offset));
        hx::change(t, pos, pos, inserted);
    }
    return apply(e, t);
}

fn insert_mode(e: Editor&, append: bool) {
    e.mode = Mode.Insert;
    if append {
        e.restore_cursor = true;
        let last = e.ranges[e.ranges.len-1];
        if last.anchor != last.head && hx::hi(last) == hx::live.size {
            var t = hx::Transaction {};
            hx::change(t, hx::live.size, hx::live.size, eol(e.docs[e.doc]));
            let _ = apply(e, t);
        }
        for &r in e.ranges {
            let text, base = text_around(e, hx::point(hx::hi(r)));
            r = hx::range(hx::lo(r), base+hx::next_grapheme(text, hx::hi(r)-base, true));
        }
    } else {
        for &r in e.ranges { r = hx::range(hx::hi(r), hx::lo(r)); }
    }
    normalize(e);
}

fn indent_options(e: const Editor&, comments: bool = false) -> hx::IndentOptions {
    let doc .= e.docs[e.doc];
    let syntax = has_syntax(doc);
    hx::IndentOptions {
        style: doc.indent, tab_width: doc.tab_width,
        heuristic: if syntax { e.config.indent_heuristic } else { hx::IndentHeuristic.Simple },
        comments: syntax && comments, revision: doc.revision
    }
}

fn insert_with_indent(e: Editor&, end_of_line: bool) {
    let text = near_text(e);
    let ext = e.mode == Mode.Select;
    e.mode = Mode.Insert;
    var t = hx::Transaction {};
    var indent: u8[>..] = [];
    let doc .= e.docs[e.doc];
    let options = indent_options(e);
    var line = hx::LineCursor {};
    var target = 0;
    for r in e.ranges {
        let pos = hx::cursor(text, r, true);
        let changed = hx::seek_line(text, line, pos, doc.revision);
        let start = line.start;
        let end = line.end;
        if start == end {
            indent.clear();
            hx::indent_for_empty_line(text, start, options, indent);
            t.selection.push(hx::point(t.offset+start+indent.len));
            hx::change(t, start, start, indent);
        } else {
            if changed {
                target = if end_of_line { end } else { hx::skip_space(text, start, end) };
                if !end_of_line && target == end { target = start; }
            }
            t.selection.push(shifted(hx::put_cursor(text, r, target, ext, true), t.offset));
        }
    }
    let _ = apply(e, t);
}

fn open_lines(e: Editor&, below: bool, comments: bool) {
    let doc .= e.docs[e.doc];
    let continued = comments && e.config.continue_comments;
    let tokens = if continued { comment_tokens(doc) } else { "" };
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    hx::open_lines(near_text(e), e.ranges, below, count(e), eol(doc), tokens, indent_options(e, continued), t);
    if apply(e, t) { e.mode = Mode.Insert; }
}

fn add_newline(e: Editor&, below: bool) {
    let text = near_text(e);
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    let lines = eol(e.docs[e.doc]);
    let n = count(e);
    var line = hx::LineCursor {};
    for r in e.ranges {
        let at = if below { max(hx::lo(r), hx::hi(r)-1) } else { hx::lo(r) };
        let _ = hx::seek_line(text, line, at, e.docs[e.doc].revision);
        let pos = if below { min(line.lf+1, hx::live.size) } else { line.start };
        if !hx::edit_fits(t, n*lines.len) { break; }
        let a = t.data.len;
        hx::repeat_bytes(t.data, lines, n);
        hx::change_from(t, pos, pos, a);
    }
    let _ = apply(e, t);
}

fn delete_mapping(pos: i64, left: i64, right: i64) -> i64 {
    if pos < left { pos } else if pos < right { left } else { pos-(right-left) }
}

// Two cursors can backspace across the same selection. Helix computes
// each cursor's destination after its own deletion in Unicode scalars,
// before applying the deletions from later cursors. A later deletion can
// change the UTF-8 width of the character under an earlier cursor.
// Retain only the endpoints used by deletion_offsets. This keeps the
// temporary record the same size as an editor range.
struct Backspace {
    left: i64,
    right: i64,
    anchor: i64,
    head: i64,
}

fn scalar_distance(text: const u8[:], start: i64, end: i64) -> i64 {
    var count = 0;
    var at = min(start, end);
    let limit = min(text.len, max(start, end));
    while at < limit { at = hx::next_char(text, at); count += 1; }
    return if start <= end { count } else { -count };
}

fn deletion_delta(text: const u8[:], op: Backspace, pos: i64) -> i64 {
    if pos <= op.left { return scalar_distance(text, op.left, pos); }
    return scalar_distance(text, op.right, op.right+(pos-op.left));
}

// An untouched gap ends each group. Use its byte offset directly so
// distant cursors never require scanning all the text between them.
fn deletion_offsets(text: const u8[:], ops: const Backspace[:], ranges: hx::Range[:], bases: i64[>..]&) {
    var removed = 0;
    var i = 0;
    while i < ops.len {
        var end = i+1;
        var last = ops[i].right;
        var edge = last+max(0, max(ops[i].anchor, ops[i].head)-ops[i].left);
        var first = ops[i].left;
        while end < ops.len && ops[end].left < edge {
            let op = ops[end];
            first = min(first, op.left);
            edge = max(edge, op.right+max(0, max(op.anchor, op.head)-op.left));
            end += 1;
        }
        let base = first-removed;
        last = first;
        var chars = 0;
        for j in i..end {
            let op = ops[j];
            if end > i+1 {
                let gap = scalar_distance(text, last, op.left);
                let here = chars+gap;
                ranges[j] = hx::range(here+deletion_delta(text, op, op.anchor),
                                      here+deletion_delta(text, op, op.head));
                chars += max(0, gap);
                bases.push(base);
            } else { bases.push(-1); }
            removed += max(0, op.right-max(last, op.left));
            last = max(last, op.right);
        }
        i = end;
    }
}

fn scalar_offset(text: const u8[:], base: i64, delta: i64) -> i64 {
    var at = clamp(base, 0, text.len);
    var n = delta;
    while n > 0 && at < text.len { at = hx::next_char(text, at); n -= 1; }
    while n < 0 && at > 0 { at = hx::prev_char(text, at); n += 1; }
    // Selection::new merges overlaps in the unbounded coordinates.
    // Only ensure_invariants clips the resulting ranges to the file.
    return at+max(n, 0);
}

fn backspace(e: Editor&) {
    refresh_pairs(e, -1);
    var t = hx::Transaction {};
    let doc .= e.docs[e.doc];
    var last = 0;
    var removed = 0;
    var ops: Backspace[>..] = [];
    var intersects = false;
    var indent = hx::DedentCursor {};
    for r in e.ranges {
        let text, base = text_around(e, r);
        let near = shifted(r, -base);
        let at = hx::cursor(text, near, true);
        let pos = base+at;
        if base > 0 { indent = hx::DedentCursor {}; }
        var dedent = hx::dedent_at(text, at, doc.indent, doc.tab_width, indent, if base > 0 { -1 } else { doc.revision });
        if dedent >= 0 { dedent += base; }
        var left = dedent;
        if dedent < 0 {
            left = base+hx::offset_graphemes(text, at, -count(e), true);
            if left == base && base > 0 { left = hx::offset_graphemes(active_text(e), pos, -count(e), true); }
        }
        var right = pos;
        var next = hx::range(delete_mapping(r.anchor, left, right), delete_mapping(r.head, left, right));
        if pos > 0 && dedent < 0 {
            let deletion, selection, handled = hx::auto_pair_delete(text, near, e.pairs, at);
            if handled { left = base+hx::lo(deletion); right = base+hx::hi(deletion); next = shifted(selection, base); }
        }
        if e.ranges.len > 1 {
            if ops.len > 0 && left-removed < hx::hi(t.selection[ops.len-1]) { intersects = true; }
            ops.push(Backspace { left: left, right: right, anchor: next.anchor, head: next.head });
        }
        t.selection.push(shifted(next, -removed));
        removed += max(0, right-max(last, left));
        last = max(last, right);
        hx::delete(t, left, right);
    }
    if !intersects { let _ = apply(e, t); return; }
    var bases: i64[>..] = [];
    var positions: hx::Range[>..] = [];
    positions.append(t.selection);
    deletion_offsets(active_text(e), ops, positions[..], bases);
    let primary = e.primary;
    if !apply(e, t) { return; }
    for &r, i in positions {
        if bases[i] < 0 { continue; }
        r = hx::range(scalar_offset(active_text(e), bases[i], r.anchor), scalar_offset(active_text(e), bases[i], r.head));
    }
    e.ranges.clear();
    e.ranges.append(positions);
    e.primary = primary;
    hx::normalize(e.ranges, e.primary);
    normalize(e);
}

fn deletes_ahead(target: keys::Deletion) -> bool {
    match target { NextChar, NextWord, LineEnd => true, PreviousWord, LineStart => false }
}

fn delete_in_insert(e: Editor&, target: keys::Deletion, repeated: bool = false) {
    var t = hx::Transaction {};
    let forward = deletes_ahead(target);
    let word = target == keys::Deletion.PreviousWord || target == keys::Deletion.NextWord;
    // A word or a count can reach any distance.
    let text = if forward && (word || e.count > 1) { active_text(e) } else { near_text(e) };
    let count = count(e);
    // Keep an unnormalized motion for every original cursor. Adjacent
    // deletions may overlap, but each still moves its own selection.
    var destinations: hx::Range[>..] = [];
    if e.ranges.len > 1 {
        if word {
            destinations.append(e.ranges);
            hx::move_words(text, destinations, count, forward, forward, hx::Words.Word, false);
        } else if target == keys::Deletion.NextChar && count > 1 {
            destinations.append(e.ranges);
            hx::move_ranges_horizontally(text, destinations, count, false);
        }
    }
    var line = hx::LineCursor {};
    var first = 0;
    var newline = false;
    for &r, i in e.ranges {
        let pos = hx::cursor(text, r, true);
        var left = pos;
        var right = pos;
        match target {
            LineStart => {
                if hx::seek_line(text, line, pos, e.docs[e.doc].revision) {
                    first = hx::skip_space(text, line.start, line.end);
                }
                left = if pos == line.start { hx::prev_grapheme(text, pos) }
                       else if first < pos { first } else { line.start };
            },
            LineEnd => {
                let _ = hx::seek_line(text, line, pos, e.docs[e.doc].revision);
                right = if line.end == pos { min(hx::live.size, line.lf+1) } else { line.end };
            },
            PreviousWord, NextWord => {
                let dest = if destinations.len > 0 { destinations[i] }
                           else { hx::move_word(text, r, count, forward, forward, hx::Words.Word, false) };
                if forward { right = hx::hi(dest); } else { left = min(pos, hx::lo(dest)); }
            },
            NextChar => {
                right = if destinations.len > 0 { destinations[i].head }
                        else { hx::offset_graphemes(text, pos, count, true) };
            },
        }
        hx::delete(t, left, right);
        if forward && r.head > r.anchor {
            // A grouped append-mode Delete reaches the character after
            // the entire run. Keep the one-key extension in e.ranges
            // so undo restores the same selection as the first key.
            if repeated {
                t.selection.push(hx::range(r.anchor, hx::next_grapheme(text, right, true)-(right-pos)));
            }
            newline = newline || right == hx::live.size;
            r.head = if r.head == hx::live.size { r.head+1 } else { hx::next_grapheme(text, r.head, true) };
        }
    }
    // The extended heads can now intersect a neighbouring cursor.
    // Helix constructs a new Selection before mapping through deletion.
    if forward { hx::normalize(e.ranges, e.primary); normalize(e); }
    if newline { hx::change(t, hx::live.size, hx::live.size, eol(e.docs[e.doc])); }
    let _ = apply(e, t);
}

fn tab_jumps(e: const Editor&) -> bool {
    let text = near_text(e);
    if !e.config.tab_smart { return false; }
    var line = hx::LineCursor {};
    var checked = 0;
    for r in e.ranges {
        let pos = hx::cursor(text, r, true);
        if hx::seek_line(text, line, pos, e.docs[e.doc].revision) { checked = line.start; }
        if hx::skip_space(text, checked, pos) < pos { return true; }
        checked = pos;
    }
    return false;
}

fn insert_newline(e: Editor&) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, false);
    refresh_pairs(e, -1);
    let doc .= e.docs[e.doc];
    let comments = e.config.continue_comments;
    let tokens = if comments { comment_tokens(doc) } else { "" };
    hx::insert_newline(near_text(e), e.ranges, eol(doc), tokens, e.pairs, indent_options(e, comments), t, true);
    // Selection::new merges overlaps in the computed coordinates
    // before ensure_invariants clips the endpoints to EOF.
    t.primary = e.primary;
    hx::normalize(t.selection, t.primary);
    let _ = apply(e, t);
}

fn insert_tab(e: Editor&, n: i64 = 1) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    hx::insert_tab(near_text(e), e.ranges, n, e.docs[e.doc].indent, t, true);
    let _ = apply(e, t);
}

fn indent_selections(e: Editor&, n: i64) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    let doc .= e.docs[e.doc];
    hx::indent_lines(near_text(e), e.ranges, n, doc.indent, doc.tab_width, t);
    exit_select(e);
    let _ = apply(e, t);
}

// A snippet takes the key first, then the parent syntax node. Only leading
// whitespace gets a tab.
fn smart_tab(e: Editor&) {
    if !tab_jumps(e) { insert_tab(e); return; }
    if snippet::running(svc::active) { request(e, Request.Ask { svc::Command.GotoTabstop { forward: true } }); return; }
    let motion = keys::Syntax.ParentNode { end: true, .. };
    syntax_command(e, motion);
    remember(e, keys::Command.Syntax { motion }, -1);
}

// A mapped sequence can leave and re-enter Insert on one key. The
// dispatcher commits history using the final mode of the event.
fn insert_command(e: Editor&, command: keys::Insert) {
    match command {
        NormalMode => { normal_mode(e, false); },
        Before => { insert_mode(e, false); },
        After => { insert_mode(e, true); },
        LineStart => { insert_with_indent(e, false); },
        LineEnd => { insert_with_indent(e, true); },
        OpenBelow => { open_lines(e, true, true); },
        OpenAbove => { open_lines(e, false, true); },
        Newline c => { add_newline(e, c.below); },
        Checkpoint => { checkpoint(e); },
        Backspace => { backspace(e); },
        Delete c => { delete_in_insert(e, c.target); },
        LineBreak => { insert_newline(e); },
        Tab => { insert_tab(e); },
        SmartTab => { smart_tab(e); },
    }
}
