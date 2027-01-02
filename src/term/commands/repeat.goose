// helix-term/src/ui/editor.rs::InsertEvent and ui/completion.rs.
// A completion may come from disk or a server, so replay the accepted
// transaction at the new cursor instead of requesting the item again.
namespace editor;
import std;
import core.auto_pairs;
import core.graphemes;
import core.indent;
import core.line_ending;
import core.selection;
import core.snippets.active;
import lsp.state;
import core.unicode_tables;
import term.keymap;
import term.keymap.default;
import term.commands.insert;
import core.chars;
import platform.linux;
import core.comment;
import core.history;
import core.history.compose;
import core.transaction;
import view.document;
import view.editor;
import view.jump;
import lsp.result;

fn repeating_insert(e: const Editor&) -> bool {
    for frame in e.replaying { if frame.source == ReplaySource.Dot { return true; } }
    return false;
}

// Dot repeats the command which entered Insert and its recorded keys.
// An unbound run of printable scalars followed by Escape can be applied
// as one transaction when no key can trigger another command or change
// the grapheme under the cursor. Handle a single delimiter separately.
fn plain_insert(e: const Editor&, out: u8[>..]&) -> bool {
    var key: u8[>..] = [];
    var p = 0;
    var pair = false;
    while p < e.last_insert.len {
        p = keys::parse_macro(e.last_insert, p, key);
        if p < 0 || keys::override_index(e.config, Mode.Insert, "", key) >= 0 { return false; }
        if key == "esc" { return p == e.last_insert.len; }
        if keys::lookup(Mode.Insert, "", key) >= 0 { return false; }
        let ch = keys::printable(key);
        if ch < 0 || (hx::grapheme_attrs(ch)&15) != ucd::GCB_OTHER || pair { return false; }
        pair = e.config.auto_pairs && hx::pair_key(ch, e.config.pairs);
        if pair && out.len > 0 { return false; }
        push_utf8(out, ch);
    }
    false
}

// Between two dot iterations a skip can move the selection to EOF,
// or a closer can change its direction. Apply just that key, then try
// to fold the remaining keys again from the new insertion point.
fn repeat_delimiter(e: Editor&, append: bool, ch: i64, n: i64) {
    var remaining = n;
    while remaining > 0 {
        insert_mode(e, append);
        if e.error { normal_mode(e); return; }
        refresh_pairs(e, ch);
        if remaining > 1 && insert_run(e, ch, remaining, true) {
            normal_mode(e);
            return;
        }
        let ok = insert_one(e, ch);
        remaining -= 1;
        normal_mode(e, !ok || remaining == 0);
        if !ok { return; }
    }
}

// For a single cursor inside ordinary text, repeated Delete and
// Backspace remove a contiguous run. Leave indentation, automatic pair
// removal, grapheme joins, and the final character to the ordinary key.
fn delete_run(e: const Editor&, command: keys::Insert, remaining: i64) -> i64 {
    if remaining < 2 || e.ranges.len != 1 { return 1; }
    let r = e.ranges[0];
    let pos = hx::cursor(active_text(e), r, true);
    if command == (keys::Insert.Delete { keys::Deletion.NextChar }) {
        var end = pos;
        while end+1 < active_text(e).len && end-pos < remaining &&
              active_text(e)[end] >= 32 && active_text(e)[end] < 127 &&
              active_text(e)[end+1] >= 32 && active_text(e)[end+1] < 127 { end += 1; }
        return max(1, end-pos);
    }
    if command != keys::Insert.Backspace || (pos < active_text(e).len && active_text(e)[pos] >= 128) { return 1; }
    let last = if e.restore_cursor { max(r.anchor, pos-remaining) } else { max(0, pos-remaining) };
    let pairs = e.config.auto_pairs && hx::pair_key(hx::char_at(active_text(e), pos), e.config.pairs);
    var start = pos;
    while start > last {
        let c = active_text(e)[start-1];
        if c < 33 || c >= 127 || (pairs && hx::pair_key(c, e.config.pairs)) { break; }
        start -= 1;
    }
    return max(1, pos-start);
}

// Once a split lands in leading whitespace, Helix inserts a line
// ending at the line start and leaves the indentation with the cursor.
// Subsequent splits repeat the same edit. Keep overlapping starts on
// the ordinary path so later cursors can change earlier destinations.
fn split_run(e: Editor&, n: i64) -> bool {
    var line = hx::LineCursor {};
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    let doc = e.docs[e.doc];
    let newline = eol(doc);
    let bytes = newline.len*n;
    var last = 0;
    var starts: i64[>..] = [];
    for r in e.ranges {
        let pos = hx::cursor(active_text(e), r, true);
        let _ = hx::seek_line(active_text(e), line, pos, doc.revision);
        if line.start < last || hx::skip_space(active_text(e), line.start, pos) != pos { return false; }
        if e.restore_cursor && r.head > r.anchor && pos == r.anchor { return false; }
        starts.push(line.start);
        last = hx::hi(r);
    }
    if !hx::edit_fits(t, bytes*starts.len, starts.len) { let _ = edit_failure(e, t.failure); return true; }
    for r, i in e.ranges {
        let pos = hx::cursor(active_text(e), r, true);
        let first = t.data.len;
        hx::repeat_bytes(t.data, newline, n);
        let anchor = if pos > r.anchor { r.anchor } else { r.anchor+bytes };
        t.selection.push(hx::range(anchor+t.offset, r.head+bytes+t.offset));
        hx::change_from(t, starts[i], starts[i], first);
    }
    let _ = apply(e, t);
    return true;
}

fn repeat_split(e: Editor&, append: bool, n: i64) {
    if n*eol(e.docs[e.doc]).len > unix::document_limit() {
        let _ = edit_failure(e, hx::EditFailure.Document);
        return;
    }
    for i in n {
        insert_mode(e, append);
        if e.error { normal_mode(e); return; }
        if n-i > 1 && split_run(e, n-i) { normal_mode(e); return; }
        insert_newline(e);
        normal_mode(e, e.error || i+1 == n);
        if e.error { return; }
    }
}

// Repeated o and O leave one cursor per original selection. With
// simple indentation a run of plain text keeps the original prefix.
// O at the start of the buffer inserts before the line ending, while
// other openings insert after it.
fn repeat_open(e: Editor&, below: bool, n: i64) -> bool {
    if e.restore_cursor { return false; }
    let doc = e.docs[e.doc];
    let newline = eol(doc);
    var unit: u8[>..] = [];
    if !plain_insert(e, unit) { return false; }
    if unit.len > 0 {
        let first = hx::char_at(unit, 0);
        if hx::char_is_whitespace(first) || (e.config.auto_pairs && hx::pair_key(first, e.config.pairs)) {
            return false;
        }
    }
    if n*newline.len > unix::document_limit() { let _ = edit_failure(e, hx::EditFailure.Document); return true; }
    if doc.language >= 0 && (e.config.indent_heuristic != hx::IndentHeuristic.Simple || e.config.continue_comments) {
        return false;
    }
    var plan = hx::Transaction {};
    plan.budget = edit_budget(e, true);
    let options = hx::IndentOptions {
        style: doc.indent, tab_width: doc.tab_width, heuristic: hx::IndentHeuristic.Simple, revision: doc.revision, ..
    };
    hx::open_lines(active_text(e), e.ranges, below, 1, newline, "", options, plan);
    if plan.failure != hx::EditFailure.None { let _ = edit_failure(e, plan.failure); return true; }
    for op in plan.edits {
        if (unit.len == 0 && op.b-op.a != newline.len) ||
           (op.start > 0 && active_text(e)[op.start-1] == '\r' && newline.len == 1) { return false; }
    }
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    let each = plan.data.len+unit.len*plan.edits.len;
    if each > t.budget.bytes/n {
        let _ = edit_failure(e, hx::EditFailure.Document);
        return true;
    }
    if !hx::edit_fits(t, n*each, plan.edits.len) {
        let _ = edit_failure(e, t.failure);
        return true;
    }
    var row: u8[>..] = [];
    for op, i in plan.edits {
        let bytes = n*(unit.len+op.b-op.a);
        let top = plan.selection[i].head == op.start+op.b-newline.len;
        row.clear();
        let end = if top { op.b-newline.len } else { op.b };
        row.append(plan.data[op.a..end]);
        row.append(unit);
        // A blank line opened at EOF leaves a point beyond the
        // new line ending. The next o inserts before that ending.
        let eof = below && unit.len == 0 && op.start == active_text(e).len && i+1 == plan.edits.len;
        let target = op.start+t.offset+(if eof { bytes-newline.len } else if below { bytes } else { row.len });
        if top { row.append(newline); }
        let first = t.data.len;
        hx::repeat_bytes(t.data, row, n);
        t.selection.push(hx::point(target));
        hx::change_from(t, op.start, op.start, first);
    }
    if apply(e, t) { e.mode = Mode.Insert; normal_mode(e); }
    return true;
}

// Start with a full indent for each key. A cursor at column c needs
// c % width fewer spaces. Its new column is aligned apart from the
// shifts made by earlier cursors on the same line. At least one more
// cursor stays aligned after each step, independent of the dot count.
fn tab_widths(columns: i64[:], sizes: i64[:], width: i64, n: i64) {
    var first = 0;
    for _ in n {
        while first < columns.len && columns[first] == 0 { first += 1; }
        if first == columns.len { break; }
        var shift = 0;
        for i in first..columns.len {
            let short = columns[i];
            sizes[i] -= short;
            columns[i] = shift;
            shift -= short;
            if shift < 0 { shift += width; }
        }
    }
}

fn repeat_spaced_tabs(e: Editor&, n: i64, width: i64) {
    var t = hx::Transaction {};
    t.budget = edit_budget(e, true);
    if !hx::edit_fits(t, n*e.ranges.len) { let _ = edit_failure(e, t.failure); return; }
    var line = hx::LineCursor {};
    var previous = 0;
    var column = 0;
    var first = 0;
    var columns: i64[>..] = [];
    var sizes: i64[>..] = [];
    for r, i in e.ranges {
        let pos = hx::cursor(active_text(e), r, true);
        if hx::seek_line(active_text(e), line, pos, e.docs[e.doc].revision) {
            if i > first { tab_widths(columns[first..], sizes[first..], width, n); }
            previous = line.start;
            column = 0;
            first = i;
        }
        column += hx::scalar_count(active_text(e)[previous..pos]);
        previous = pos;
        columns.push(column%width);
        sizes.push(width*n);
    }
    tab_widths(columns[first..], sizes[first..], width, n);
    var total = 0;
    for size in sizes { total += size; }
    if !hx::edit_fits(t, total) { let _ = edit_failure(e, t.failure); return; }
    for r, i in e.ranges {
        let pos = hx::cursor(active_text(e), r, true);
        let start = t.data.len;
        t.data.resize(start+sizes[i], ' ');
        hx::change_from(t, pos, pos, start);
    }
    let _ = apply(e, t);
}

// A tab aligns the first insertion to the next scalar tab stop.
// Later tabs have the full indent width unless an earlier cursor is
// also inserting on this line. Smart Tab may invoke syntax or snippets.
fn repeat_tab(e: Editor&, append: bool, n: i64, smart: bool) -> bool {
    let doc = e.docs[e.doc];
    let last = e.ranges[e.ranges.len-1];
    if append && hx::hi(last) == active_text(e).len && active_text(e).len > 0 &&
       (active_text(e)[active_text(e).len-1] == '\r' || (last.anchor == last.head && e.ranges.len > 1)) { return false; }
    let dynamic = smart && e.config.tab_smart && (doc.language >= 0 || snippet::running(svc::active));
    var same_line = false;
    if dynamic || doc.indent != 0 {
        var line = hx::LineCursor {};
        var checked = 0;
        let attrs = hx::grapheme_attrs(' ');
        for r in e.ranges {
            let pos = if append { hx::hi(r) } else { hx::lo(r) };
            if hx::seek_line(active_text(e), line, pos, doc.revision) { checked = line.start; }
            else if doc.indent != 0 { same_line = true; }
            if doc.indent != 0 && !stable_target(active_text(e), pos, attrs, hx::char_at(active_text(e), pos)) { return false; }
            if dynamic && hx::skip_space(active_text(e), checked, pos) < pos { return false; }
            checked = pos;
        }
    }
    insert_mode(e, append);
    // Append may merge adjacent cursors. Test for a jump against the
    // same normalized targets the actual smart_tab command would see.
    if !e.error && (!smart || !tab_jumps(e)) {
        if same_line { repeat_spaced_tabs(e, n, hx::indent_unit(doc.indent).len); }
        else { insert_tab(e, n); }
    }
    normal_mode(e);
    return true;
}

fn repeat_bound_insert(e: Editor&, append: bool, n: i64) -> bool {
    if !starts_with(e.last_insert, "<") || keys::override_index(e.config, Mode.Insert, "", "esc") >= 0 {
        return false;
    }
    var key: u8[>..] = [];
    let p = keys::parse_macro(e.last_insert, 0, key);
    if p < 0 || e.last_insert[p..] != "<esc>" { return false; }
    let command, found = keys::default_command(e.config, Mode.Insert, key);
    if !found { return false; }
    match command {
        Insert c => match c.insert {
            LineBreak => { repeat_split(e, append, n); return true; },
            Tab, SmartTab => { return repeat_tab(e, append, n, c.insert == keys::Insert.SmartTab); },
            Backspace, Delete => { repeat_delete(e, c.insert, append, n); return true; },
            _ => { return false; },
        },
        _ => { return false; },
    }
}

fn repeat_delete(e: Editor&, command: keys::Insert, append: bool, n: i64) {
    let forward = match command { Delete d => deletes_ahead(d.target), _ => false };
    var before: hx::Range[>..] = [];
    var remaining = n;
    while remaining > 0 {
        let primary = e.primary;
        let size = active_text(e).len;
        let revision = e.docs[e.doc].revision;
        let last = e.ranges[e.ranges.len-1];
        let eager = append && hx::hi(last) == size && last.anchor != last.head;
        let final_line = append && (forward != eager) && ends_with(active_text(e), eol(e.docs[e.doc]));
        before.clear();
        before.append(e.ranges);
        insert_mode(e, append);
        if e.error { normal_mode(e); return; }
        let run = delete_run(e, command, remaining);
        e.count = run;
        match command {
            Delete d => { delete_in_insert(e, d.target, run > 1 && append); },
            _ => { backspace(e); },
        }
        e.count = 0;
        normal_mode(e, false);
        remaining -= run;
        // Deleting the final line ending in Append can immediately put
        // it back. The next iteration has the same selection and text.
        if e.error || (size == active_text(e).len && primary == e.primary && before[..] == e.ranges[..] &&
                       (revision == e.docs[e.doc].revision || final_line)) { break; }
    }
    checkpoint(e);
}

fn repeat_plain(e: Editor&, n: i64) -> bool {
    if n <= 1 || e.sticky.len > 0 || e.insert_changes.len > 0 || repeating_insert(e) { return false; }
    let entry = match e.insert_command { Insert c => c.insert, _ => keys::Insert.Checkpoint };
    match entry {
        NormalMode => {
            if e.last_insert.len > 0 { return false; }
            normal_mode(e);
            return true;
        },
        OpenBelow => { return repeat_open(e, true, n); },
        OpenAbove => { return repeat_open(e, false, n); },
        Before, After => {},
        _ => { return false; },
    }
    let append = entry == keys::Insert.After;
    if !append && e.restore_cursor { return false; }
    if repeat_bound_insert(e, append, n) { return true; }
    var unit: u8[>..] = [];
    if !plain_insert(e, unit) { return false; }
    let last = e.ranges[e.ranges.len-1];
    let newline = append && hx::hi(last) == active_text(e).len && last.anchor != last.head;
    // An empty cursor at EOF suppresses the extra newline. A selection
    // ending at that cursor then changes its target after the first pass.
    if append && last.anchor == last.head && e.ranges.len > 1 &&
       hx::hi(e.ranges[e.ranges.len-2]) == last.head { return false; }
    // At EOF append can create a CRLF from an existing lone carriage
    // return. That changes the initial selection before the first key.
    if newline && active_text(e)[active_text(e).len-1] == '\r' { return false; }
    if unit.len > 0 {
        let first = hx::char_at(unit, 0);
        if e.config.auto_pairs && hx::next_char(unit, 0) == unit.len &&
           (hx::pair_key(first, e.config.pairs) || hx::char_is_space(first)) {
            repeat_delimiter(e, append, first, n);
            return true;
        }
        let attrs = hx::grapheme_attrs(first);
        let space = e.config.auto_pairs && hx::char_is_space(first);
        for r in e.ranges {
            let at = if append { hx::hi(r) } else { hx::lo(r) };
            if !stable_target(active_text(e), at, attrs, hx::char_at(active_text(e), at)) ||
               (space && hx::possible_pair(active_text(e), at, first, e.config.pairs)) { return false; }
        }
    }
    let bytes = unit.len*n;
    let budget = edit_budget(e, true);
    let extra = if newline { eol(e.docs[e.doc]).len } else { 0 };
    var targets = e.ranges.len;
    if append && targets > 1 && bytes > (min(budget.bytes, budget.history)-extra)/targets {
        // Append merges adjacent selections before typing. Count the
        // merged ranges before rejecting a large but valid operation.
        var extended: hx::Range[>..] = [];
        for r in e.ranges { extended.push(hx::range(hx::lo(r), hx::next_grapheme(active_text(e), hx::hi(r), true))); }
        var primary = e.primary;
        hx::normalize(extended, primary);
        targets = extended.len;
    }
    if extra > budget.bytes || bytes > (budget.bytes-extra)/targets {
        let _ = edit_failure(e, hx::EditFailure.Document);
        return true;
    }
    if extra > budget.history || bytes > (budget.history-extra)/targets {
        let _ = edit_failure(e, hx::EditFailure.History);
        return true;
    }
    insert_mode(e, append);
    if unit.len > 0 && !e.error {
        var t = hx::Transaction {};
        t.budget = edit_budget(e, true);
        for r in e.ranges {
            let at = hx::cursor(active_text(e), r, true);
            if !hx::edit_fits(t, bytes, 1) { break; }
            let start = t.data.len;
            hx::repeat_bytes(t.data, unit, n);
            t.selection.push(shifted(ordinary_insert(r, at, bytes), t.offset));
            hx::change_from(t, at, at, start);
        }
        let _ = apply(e, t);
    }
    normal_mode(e);
    return true;
}

// Service completions are assembled before they reach editor.apply.
// Check the entire action, including its undo snapshots, before touching
// the active snippet or recording an identity edit for the preview.
fn completion_budget(e: const Editor&) -> hx::EditBudget {
    let limit = unix::document_limit();
    let pending = e.docs[e.doc].branch.pending;
    var budget = edit_budget(e, true);
    budget.edits = max(0, limit/40-e.history.patches.len);
    if e.history.steps.len >= limit/16 || (!pending && e.history.revisions.len >= limit/136) {
        budget.edits = 0;
    }
    let before = if pending { 0 } else { e.ranges.len };
    budget.selections = max(0, limit/32-e.history.ranges.len-before);
    budget
}

fn completion_point(e: Editor&) {
    let branch = e.docs[e.doc].branch;
    e.completion_start = cursor(e);
    e.completion_doc = e.doc;
    e.completion_revision = e.docs[e.doc].revision;
    e.completion_pending = if branch.pending { branch.current } else { -1 };
    e.completion_step = hx::mark_step(e.history, branch);
    e.completion_event = e.last_insert.len;
    if branch.pending { e.completion_before = e.history.revisions[branch.current]; }
    e.completion_ranges.clear();
    e.completion_ranges.append(e.ranges);
    e.completion_primary = e.primary;
}

// Helix applies and restores the preview in the actual document. When
// that replaced existing text, restoration leaves an identity replacement
// in history. Our preview is render-only. Record that single replacement
// at acceptance without sending a temporary edit to the language server.
fn preview_history(e: Editor&, start: i64, end: i64) {
    var t = hx::Transaction {};
    hx::change(t, start, end, active_text(e)[start..end]);
    hx::record(e.history, e.docs[e.doc].branch, active_text(e), e.completion_ranges, e.completion_primary, t);
}

// There is an undo boundary immediately before an accepted completion.
// Filtering happens after its savepoint. Keep those keys on the same
// side of the boundary as the accepted item. A cancelled menu has no
// effect on undo. Only the changed bytes are needed to split the history.
fn completion_checkpoint(e: Editor&) {
    if e.completion_doc != e.doc { return; }
    // A synthetic preview can add a revision and a pair of snapshots.
    // Always leave room for the accepted edit itself.
    let limit = unix::document_limit();
    let ranges = 2*e.completion_ranges.len + e.ranges.len + max(e.ranges.len, svc::result.selections.len);
    if ranges > limit/32-e.history.ranges.len || e.history.revisions.len+2 > limit/136 ||
       e.history.steps.len+2 > limit/16 || e.history.patches.len+1+svc::result.edits.len > limit/40 {
        return;
    }
    var cost = 0;
    for op in svc::result.edits { cost += op.end-op.start+op.b-op.a; }
    let pending = e.completion_pending >= 0;
    var start_byte = e.completion_start;
    var end_byte = start_byte;
    if !pending && e.config.preview_completion {
        let at = cursor(e);
        for op in svc::result.edits {
            if op.start <= at && at <= op.end {
                start_byte = min(start_byte, op.start);
                end_byte = max(end_byte, e.completion_start+op.end-at);
            }
        }
    }
    let preview = start_byte >= 0 && start_byte < end_byte &&
                  e.history.data.len+2*(end_byte-start_byte)+cost <= limit;
    if e.completion_revision == e.docs[e.doc].revision {
        if preview && end_byte <= active_text(e).len { preview_history(e, start_byte, end_byte); }
        checkpoint(e);
        return;
    }
    let id = e.docs[e.doc].branch.current;
    if !e.docs[e.doc].branch.pending || (pending && e.completion_pending != id) || (!pending && !preview) { return; }
    let before = e.completion_before;
    let now = e.history.revisions[id];
    let step = e.completion_step;
    if (pending && (before.first != now.first || before.timestamp != now.timestamp)) || (!pending && now.first != step) ||
       now.end != e.history.steps.len || step >= now.end { return; }
    let first = e.history.steps[step].first;
    if first >= e.history.steps[step].end { return; }
    let start = e.history.patches[first].deleted;
    var tail = hx::Batch {};
    var tmp = hx::Batch {};
    hx::combine_steps(e.history.steps[step..], e.history.patches, e.history.data, tail);
    while tail.steps.len > 1 {
        hx::combine_steps(tail.steps, tail.patches, tail.data, tmp);
        hx::combine_steps(tmp.steps, tmp.patches, tmp.data, tail);
    }
    var forward = hx::Transaction {};
    var reverse = hx::Transaction {};
    for op in tail.patches {
        hx::change(forward, op.old_start, op.old_start+op.inserted-op.deleted, tail.data[op.inserted..op.end]);
        hx::change(reverse, op.new_start, op.new_start+op.end-op.inserted, tail.data[op.deleted..op.inserted]);
    }
    // The view and service state already include the filtering input.
    // Reconstruct the earlier text only while writing the undo records.
    if preview && end_byte > active_text(e).len+reverse.offset { return; }
    svc::record_change(reverse);
    hx::apply_text(hx::live, reverse);
    e.history.steps.pop_n(e.history.steps.len-step);
    e.history.patches.pop_n(e.history.patches.len-first);
    e.history.data.pop_n(e.history.data.len-start);
    if pending { e.history.revisions[id] = before; }
    else {
        e.history.revisions[id].end = step;
        e.history.revisions[id].delta = 0;
        preview_history(e, start_byte, end_byte);
    }
    hx::checkpoint(e.history, e.docs[e.doc].branch, e.completion_ranges, e.completion_primary);
    if id == e.docs[e.doc].branch.current { map_committed(e.jumps, e.doc, e.history, id); }
    hx::record(e.history, e.docs[e.doc].branch, active_text(e), e.completion_ranges, e.completion_primary, forward);
    svc::record_change(forward);
    hx::apply_text(hx::live, forward);
}

// RequestCompletion records a savepoint. On dot, Helix restores that
// savepoint at CompletionApply. Drop the intervening filter keys from
// the replay and measure the primary edit against the original prefix.
// History keeps byte offsets for every cursor while dot counts scalars.
fn completion_filter_delta(e: const Editor&, cursor: i64) -> i64, bool {
    if e.completion_doc != e.doc || e.completion_event >= e.last_insert.len ||
       e.completion_step >= e.history.steps.len || e.completion_primary != e.primary ||
       e.completion_ranges.len != e.ranges.len { return 0, false; }
    let branch = e.docs[e.doc].branch;
    let rev = e.history.revisions[branch.current];
    if !branch.pending || rev.first > e.completion_step || rev.end != e.history.steps.len ||
       (e.completion_pending >= 0 && branch.current != e.completion_pending) { return 0, false; }
    var delta = 0;
    var at = cursor;
    var i = rev.end;
    while i > e.completion_step {
        i -= 1;
        let step = e.history.steps[i];
        if step.end-step.first != e.ranges.len { return 0, false; }
        let op = e.history.patches[step.first+e.primary];
        if op.new_start+op.end-op.inserted != at { return 0, false; }
        at = op.old_start+op.inserted-op.deleted;
        delta += hx::scalar_count(e.history.data[op.inserted..op.end]);
        delta -= hx::scalar_count(e.history.data[op.deleted..op.inserted]);
    }
    return delta, at == e.completion_start;
}

fn remember_completion(e: Editor&) {
    if e.mode != Mode.Insert || repeating_insert(e) || svc::result.edits.len == 0 { return; }
    let at = cursor(e);
    let delta, restore = completion_filter_delta(e, at);
    // Only the changes covering the primary trigger are part of dot.
    // In particular, do not insert an import a second time.
    for op in svc::result.edits {
        if at < op.start || at > op.end || op.start < 0 || op.end > active_text(e).len { continue; }
        let first = e.insert_text.len;
        if op.b-op.a > unix::document_limit()-first || e.insert_changes.len >= unix::document_limit()/40 { break; }
        var before = hx::scalar_count(active_text(e)[op.start..at]);
        if restore && before >= delta {
            e.last_insert.pop_n(e.last_insert.len-e.completion_event);
            before -= delta;
        }
        e.insert_text.append(svc::result.data[op.a..op.b]);
        e.insert_changes.push(CompletionChange {
            event: e.last_insert.len, before: before,
            after: hx::scalar_count(active_text(e)[at..op.end]), first: first, end: e.insert_text.len,
        });
    }
    completion_checkpoint(e);
}

fn repeat_completion(e: Editor&, event: i64) {
    if e.insert_changes.len == 0 || e.mode != Mode.Insert { return; }
    var t = hx::Transaction { budget: edit_budget(e, false), .. };
    let at = cursor(e);
    for change in e.insert_changes {
        if change.event < event { continue; }
        if change.event > event { break; }
        var a = at;
        var b = at;
        for _ in change.before { if a == 0 { break; } a = hx::prev_char(active_text(e), a); }
        for _ in change.after { if b >= active_text(e).len { break; } b = hx::next_char(active_text(e), b); }
        hx::change(t, a, b, e.insert_text[change.first..change.end]);
    }
    if t.edits.len > 0 { let _ = apply(e, t); }
}
