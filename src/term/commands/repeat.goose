// helix-term/src/ui/editor.rs::InsertEvent and ui/completion.rs.
// A completion may come from disk or a server, so replay the accepted
// transaction at the new cursor instead of requesting the item again.
namespace editor;
import std;
import core.auto_pairs;
import core.graphemes;
import core.selection;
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
    for frame in e.replaying { if frame.name == -3 { return true; } }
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
        p = keys::parse_macro(e.last_insert,p,key);
        if p < 0 || keys::override_index(e.config,"insert","",key) >= 0 { return false; }
        if key == "esc" { return p == e.last_insert.len; }
        if keys::lookup("insert","",key) >= 0 { return false; }
        let ch = keys::printable(key);
        if ch < 0 || (hx::grapheme_attrs(ch)&15) != ucd::GCB_OTHER || pair { return false; }
        pair = e.config.auto_pairs && hx::pair_key(ch,e.config.pairs);
        if pair && out.len > 0 { return false; }
        push_utf8(out,ch);
    }
    false
}

// Between two dot iterations a skip can move the selection to EOF,
// or a closer can change its direction. Apply just that key, then try
// to fold the remaining keys again from the new insertion point.
fn repeat_delimiter(e: Editor&, append: bool, ch: i64, n: i64) {
    var remaining = n;
    while remaining > 0 {
        insert_mode(e,append);
        if e.error { normal_mode(e); return; }
        refresh_pairs(e,ch);
        if remaining > 1 && insert_run(e,ch,remaining,true) {
            normal_mode(e);
            return;
        }
        let ok = insert_one(e,ch);
        remaining -= 1;
        normal_mode(e,!ok || remaining == 0);
        if !ok { return; }
    }
}

// For a single cursor inside ordinary text, repeated Delete and
// Backspace remove a contiguous run. Leave indentation, automatic pair
// removal, grapheme joins, and the final character to the ordinary key.
fn delete_run(e: const Editor&, cmd: const u8[:], remaining: i64) -> i64 {
    if remaining < 2 || e.ranges.len != 1 { return 1; }
    let r = e.ranges[0];
    let pos = hx::cursor(e.text,r,true);
    if cmd == "delete_char_forward" {
        var end = pos;
        while end+1 < e.text.len && end-pos < remaining &&
              e.text[end] >= 32 && e.text[end] < 127 &&
              e.text[end+1] >= 32 && e.text[end+1] < 127 { end += 1; }
        return max(1,end-pos);
    }
    if cmd != "delete_char_backward" || (pos < e.text.len && e.text[pos] >= 128) { return 1; }
    let last = if e.restore_cursor { max(r.anchor,pos-remaining) } else { max(0,pos-remaining) };
    let pairs = e.config.auto_pairs && hx::pair_key(hx::char_at(e.text,pos),e.config.pairs);
    var start = pos;
    while start > last {
        let c = e.text[start-1];
        if c < 33 || c >= 127 || (pairs && hx::pair_key(c,e.config.pairs)) { break; }
        start -= 1;
    }
    return max(1,pos-start);
}

fn repeat_delete(e: Editor&, append: bool, n: i64) -> bool {
    if !starts_with(e.last_insert,"<") || keys::override_index(e.config,"insert","","esc") >= 0 {
        return false;
    }
    var key: u8[>..] = [];
    let p = keys::parse_macro(e.last_insert,0,key);
    if p < 0 || e.last_insert[p..] != "<esc>" || keys::override_index(e.config,"insert","",key) >= 0 {
        return false;
    }
    let id = keys::lookup("insert","",key);
    if id < 0 { return false; }
    let cmd = keys::BINDINGS[id].command;
    let forward = cmd == "delete_char_forward" || cmd == "delete_word_forward" || cmd == "kill_to_line_end";
    if !forward && cmd != "delete_char_backward" && cmd != "delete_word_backward" && cmd != "kill_to_line_start" {
        return false;
    }
    var before: hx::Range[>..] = [];
    var remaining = n;
    while remaining > 0 {
        let primary = e.primary;
        let size = e.text.len;
        let revision = e.docs[e.doc].revision;
        let last = e.ranges[e.ranges.len-1];
        let eager = append && hx::hi(last) == size && last.anchor != last.head;
        let final_line = append && (forward != eager) && ends_with(e.text,eol(e.docs[e.doc]));
        before.clear();
        before.append(e.ranges);
        insert_mode(e,append);
        if e.error { normal_mode(e); return true; }
        let run = delete_run(e,cmd,remaining);
        e.count = run;
        if run > 1 && append && forward { delete_in_insert(e,cmd,true); }
        else { let _ = insert_command(e,cmd); }
        e.count = 0;
        normal_mode(e,false);
        remaining -= run;
        // Deleting the final line ending in Append can immediately put
        // it back. The next iteration has the same selection and text.
        if e.error || (size == e.text.len && primary == e.primary && before[..] == e.ranges[..] &&
                       (revision == e.docs[e.doc].revision || final_line)) { break; }
    }
    checkpoint(e);
    return true;
}

fn repeat_plain(e: Editor&, n: i64) -> bool {
    if n <= 1 || e.sticky.len > 0 || e.insert_changes.len > 0 || repeating_insert(e) { return false; }
    if e.insert_command == "normal_mode" && e.last_insert.len == 0 {
        normal_mode(e);
        return true;
    }
    let append = e.insert_command == "append_mode";
    if !append && e.insert_command != "insert_mode" { return false; }
    if !append && e.restore_cursor { return false; }
    if repeat_delete(e,append,n) { return true; }
    var unit: u8[>..] = [];
    if !plain_insert(e,unit) { return false; }
    let last = e.ranges[e.ranges.len-1];
    let newline = append && hx::hi(last) == e.text.len && last.anchor != last.head;
    // An empty cursor at EOF suppresses the extra newline. A selection
    // ending at that cursor then changes its target after the first pass.
    if append && last.anchor == last.head && e.ranges.len > 1 &&
       hx::hi(e.ranges[e.ranges.len-2]) == last.head { return false; }
    // At EOF append can create a CRLF from an existing lone carriage
    // return. That changes the initial selection before the first key.
    if newline && e.text[e.text.len-1] == '\r' { return false; }
    if unit.len > 0 {
        let first = hx::char_at(unit,0);
        if e.config.auto_pairs && hx::next_char(unit,0) == unit.len &&
           (hx::pair_key(first,e.config.pairs) || hx::char_is_space(first)) {
            repeat_delimiter(e,append,first,n);
            return true;
        }
        let attrs = hx::grapheme_attrs(first);
        let space = e.config.auto_pairs && hx::char_is_space(first);
        for r in e.ranges {
            let at = if append { hx::hi(r) } else { hx::lo(r) };
            if !stable_target(e.text,at,attrs,hx::char_at(e.text,at)) ||
               (space && hx::possible_pair(e.text,at,first,e.config.pairs)) { return false; }
        }
    }
    let bytes = unit.len*n;
    let budget = edit_budget(e,true);
    let extra = if newline { eol(e.docs[e.doc]).len } else { 0 };
    var targets = e.ranges.len;
    if append && targets > 1 && bytes > (min(budget.bytes,budget.history)-extra)/targets {
        // Append merges adjacent selections before typing. Count the
        // merged ranges before rejecting a large but valid operation.
        var extended: hx::Range[>..] = [];
        for r in e.ranges { extended.push(hx::range(hx::lo(r),hx::next_grapheme(e.text,hx::hi(r),true))); }
        var primary = e.primary;
        hx::normalize(extended,primary);
        targets = extended.len;
    }
    if extra > budget.bytes || bytes > (budget.bytes-extra)/targets {
        let _ = edit_failure(e,hx::EditFailure.Document);
        return true;
    }
    if extra > budget.history || bytes > (budget.history-extra)/targets {
        let _ = edit_failure(e,hx::EditFailure.History);
        return true;
    }
    insert_mode(e,append);
    if unit.len > 0 && !e.error {
        var t = hx::Transaction {};
        t.budget = edit_budget(e,true);
        for r in e.ranges {
            let at = hx::cursor(e.text,r,true);
            if !hx::edit_fits(t,bytes,1) { break; }
            let start = t.data.len;
            hx::repeat_bytes(t.data,unit,n);
            t.selection.push(shifted(ordinary_insert(r,at,bytes),t.offset));
            hx::change_from(t,at,at,start);
        }
        let _ = apply(e,t);
    }
    normal_mode(e);
    return true;
}

fn completion_point(e: Editor&) {
    let branch = e.docs[e.doc].branch;
    e.completion_start = cursor(e);
    e.completion_doc = e.doc;
    e.completion_revision = e.docs[e.doc].revision;
    e.completion_pending = if branch.pending { branch.current } else { -1 };
    e.completion_step = e.history.steps.len;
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
    hx::change(t,start,end,e.text[start..end]);
    hx::record(e.history,e.docs[e.doc].branch,e.text,e.completion_ranges,e.completion_primary,t);
}

// There is an undo boundary immediately before an accepted completion.
// Filtering happens after its savepoint. Keep those keys on the same
// side of the boundary as the accepted item. A cancelled menu has no
// effect on undo. Only the changed bytes are needed to split the history.
fn completion_checkpoint(e: Editor&) {
    if e.completion_doc != e.doc { return; }
    let pending = e.completion_pending >= 0;
    var start_byte = e.completion_start;
    var end_byte = start_byte;
    if !pending && e.config.preview_completion {
        let at = cursor(e);
        for op in svc::result.edits {
            if op.start <= at && at <= op.end {
                start_byte = min(start_byte,op.start);
                end_byte = max(end_byte,e.completion_start+op.end-at);
            }
        }
    }
    let preview = start_byte >= 0 && start_byte < end_byte &&
                  e.history.data.len+2*(end_byte-start_byte) <= unix::document_limit();
    if e.completion_revision == e.docs[e.doc].revision {
        if preview && end_byte <= e.text.len { preview_history(e,start_byte,end_byte); }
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
    hx::combine_steps(e.history.steps[step..],e.history.patches,e.history.data,tail);
    while tail.steps.len > 1 {
        hx::combine_steps(tail.steps,tail.patches,tail.data,tmp);
        hx::combine_steps(tmp.steps,tmp.patches,tmp.data,tail);
    }
    var forward = hx::Transaction {};
    var reverse = hx::Transaction {};
    for op in tail.patches {
        hx::change(forward,op.old_start,op.old_start+op.inserted-op.deleted,tail.data[op.inserted..op.end]);
        hx::change(reverse,op.new_start,op.new_start+op.end-op.inserted,tail.data[op.deleted..op.inserted]);
    }
    // The view and service state already include the filtering input.
    // Reconstruct the earlier text only while writing the undo records.
    if preview && end_byte > e.text.len+reverse.offset { return; }
    hx::apply_text(e.text,reverse);
    e.history.steps.pop_n(e.history.steps.len-step);
    e.history.patches.pop_n(e.history.patches.len-first);
    e.history.data.pop_n(e.history.data.len-start);
    if pending { e.history.revisions[id] = before; }
    else {
        e.history.revisions[id].end = step;
        e.history.revisions[id].delta = 0;
        preview_history(e,start_byte,end_byte);
    }
    hx::checkpoint(e.history,e.docs[e.doc].branch,e.completion_ranges,e.completion_primary);
    if id == e.docs[e.doc].branch.current { map_committed(e.jumps,e.doc,e.history,id,e.text); }
    hx::record(e.history,e.docs[e.doc].branch,e.text,e.completion_ranges,e.completion_primary,forward);
    hx::apply_text(e.text,forward);
}

fn remember_completion(e: Editor&) {
    if e.mode != Mode.Insert || repeating_insert(e) || svc::result.edits.len == 0 { return; }
    let at = cursor(e);
    // Only the changes covering the primary trigger are part of dot.
    // In particular, do not insert an import a second time.
    for op in svc::result.edits {
        if at < op.start || at > op.end || op.start < 0 || op.end > e.text.len { continue; }
        let first = e.insert_text.len;
        if op.b-op.a > unix::document_limit()-first { break; }
        e.insert_text.append(svc::result.data[op.a..op.b]);
        e.insert_changes.push(CompletionChange {
            event:e.last_insert.len, before:hx::scalar_count(e.text[op.start..at]),
            after:hx::scalar_count(e.text[at..op.end]), first:first, end:e.insert_text.len,
        });
    }
    completion_checkpoint(e);
}

fn repeat_completion(e: Editor&, event: i64) {
    if e.insert_changes.len == 0 || e.mode != Mode.Insert { return; }
    var t = hx::Transaction {};
    let at = cursor(e);
    for change in e.insert_changes {
        if change.event < event { continue; }
        if change.event > event { break; }
        var a = at;
        var b = at;
        for _ in change.before { if a == 0 { break; } a = hx::prev_char(e.text,a); }
        for _ in change.after { if b >= e.text.len { break; } b = hx::next_char(e.text,b); }
        hx::change(t,a,b,e.insert_text[change.first..change.end]);
    }
    if t.edits.len > 0 { let _ = apply(e,t); }
}
