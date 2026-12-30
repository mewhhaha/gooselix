// helix-term/src/ui/editor.rs::InsertEvent and ui/completion.rs.
// A completion may come from disk or a server, so replay the accepted
// transaction at the new cursor instead of requesting the item again.
namespace editor;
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
