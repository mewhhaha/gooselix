// The active document snapshot is shared by the LSP, DAP and Git handlers.
// Version numbers are monotonic across file switches as well as local edits.
namespace svc;

import lsp.lib;
import core.transaction;
import platform.linux;

root struct Buffer {
    path: u8[>..] = [], uri: u8[>..] = [], language: u8[>..] = [], cwd: u8[>..] = [],
    text_bytes: u8[>..] = [], starts: i64[>..] = [],
    window: hx::TextWindow = hx::TextWindow {},
    // The logical sizes of both arrays. They only grow while a caller
    // can hold a slice of them.
    stored: i64 = 0, rows: i64 = 0,
    // Edits that the arrays do not contain yet, with the inserted bytes.
    behind: bool = false, late: diff::Change[>..] = [], late_data: u8[>..] = [], late_at: i64[>..] = [],
    length: i64 = 0, compact_at: i64 = 0,
    version: i64 = 0,
    editor_revision: i64 = -1,
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
    tab_width: i64 = 4, spaces: bool = true,
    ranges: hx::Range[>..] = [],
    primary: i64 = 0, selecting: bool = false, count: i64 = 1,
}

// Every key copies the bytes of late edits again.
let LATE_BYTES = 262144;
var buffer = Buffer {};
var next_revision: i64 = 1;

// Applying an edit moves half of a large file on average, and most keys
// need no service to read the text. Collect edits until one does.
inline fn snapshot_text() -> const u8[:] {
    if buffer.behind { apply_late(); }
    return buffer.text_bytes[buffer.window.start..buffer.window.start+buffer.stored];
}

inline fn snapshot_rows() -> const i64[:] {
    if buffer.behind { apply_late(); }
    return buffer.starts[..buffer.rows];
}

fn snapshot_byte(at: i64) -> u8 {
    if !buffer.behind { return buffer.text_bytes[buffer.window.start+at]; }
    // Find the last edit that starts at or before the byte.
    var a = 0;
    var b = buffer.late.len;
    while a < b {
        let mid = a+(b-a)/2;
        if buffer.late[mid].a <= at { a = mid+1; } else { b = mid; }
    }
    if a == 0 { return buffer.text_bytes[buffer.window.start+at]; }
    let h = buffer.late[a-1];
    if at >= h.b { return buffer.text_bytes[buffer.window.start+h.end+at-h.b]; }
    buffer.late_data[buffer.late_at[a-1]+at-h.a]
}

// lsp::valid_boundary without applying late edits.
fn snapshot_boundary(at: i64) -> bool {
    if at <= 0 || at >= buffer.length { return at == 0 || at == buffer.length; }
    let ch = snapshot_byte(at);
    (ch & 192) != 128 && (ch != '\n' || snapshot_byte(at-1) != '\r')
}

fn revision() -> i64 {
    let v = next_revision;
    next_revision++;
    v
}

// An editor transaction addresses the old text and an insertion arena.
// Preserve just the byte gaps in the before/after snapshots. No buffer
// or transaction storage is borrowed across calls into the editor.
var pending_changes: diff::Change[>..] = [];
var pending_revision: i64 = -1;
var pending_editor_revision: i64 = -1;
var current_changes: diff::Change[>..] = [];
var changed_from: i64 = -1;
var changed_to: i64 = -1;

fn forget_transaction() {
    pending_changes.clear();
    pending_revision = -1;
    pending_editor_revision = -1;
}

fn record_transaction(path: const u8[:], t: const hx::Transaction&, editor_revision: i64 = -1) {
    forget_transaction();
    if path != buffer.path || t.edits.len == 0 { return; }
    var offset = 0;
    for edit in t.edits {
        let a = edit.start + offset;
        let b = a + edit.b - edit.a;
        pending_changes.push(diff::Change { edit.start, edit.end, a, b });
        offset = b - edit.end;
    }
    pending_revision = buffer.version;
    pending_editor_revision = editor_revision;
}

// Document::apply_history_steps composes each replayed ChangeSet before
// notifying language servers. The intermediate bytes are already in the
// editor, so combine just the ranges in their common coordinate system.
// Walk each connected group of changed or inserted spans. A gap between
// groups survives unchanged, with the original and final offsets below.
fn compose_history(prior: const diff::Change[:], edits: const hx::Edit[:], out: diff::Change[>..]&) {
    var i = 0;
    var j = 0;
    var old_shift = 0;
    var new_shift = 0;
    while i < prior.len || j < edits.len {
        var lo = if i < prior.len { prior[i].a } else { edits[j].start };
        if j < edits.len { lo = min(lo,edits[j].start); }
        let start = lo+old_shift;
        let a = lo+new_shift;
        var hi = lo;
        while true {
            if i < prior.len && prior[i].a <= hi {
                let left = prior[i];
                old_shift += left.end-left.start-(left.b-left.a);
                hi = max(hi,left.b);
                i++;
            } else if j < edits.len && edits[j].start <= hi {
                let right = edits[j];
                new_shift += right.b-right.a-(right.end-right.start);
                hi = max(hi,right.end);
                j++;
            } else { break; }
        }
        let end = hi+old_shift;
        let b = hi+new_shift;
        if start != end || a != b { out.push(diff::Change { start, end, a, b }); }
    }
}

fn record_history(t: const hx::Transaction&, first: bool, before: i64, after: i64) {
    if first {
        forget_transaction();
        pending_revision = buffer.version;
    } else if pending_revision != buffer.version || pending_editor_revision != before {
        forget_transaction();
        return;
    }
    if pending_changes.len+t.edits.len > unix::document_limit()/32 {
        forget_transaction();
        return;
    }
    var merged: diff::Change[>..] = [];
    compose_history(pending_changes,t.edits,merged);
    pending_changes.clear();
    pending_changes.append(merged);
    pending_editor_revision = after;
}

// A macro, a reload or history travel can change more than the recorded
// transaction before the next sync. A matching editor revision identifies
// exactly one application of this transaction. Otherwise verify every
// retained byte, including the tail, against the new snapshot.
fn valid_transaction(text: const u8[:], editor_revision: i64 = -1) -> bool {
    let exact = editor_revision >= 0 && pending_editor_revision == editor_revision;
    if pending_revision != buffer.version || pending_changes.len == 0 { return false; }
    var previous = 0;
    var current = 0;
    for h in pending_changes {
        if h.start < previous || h.end < h.start || h.end > buffer.length ||
           h.a < current || h.b < h.a || h.b > text.len ||
           !snapshot_boundary(h.start) || !snapshot_boundary(h.end) ||
           !lsp::valid_boundary(text, h.a) || !lsp::valid_boundary(text, h.b) ||
           h.start-previous != h.a-current ||
           (!exact && snapshot_text()[previous..h.start] != text[current..h.a]) { return false; }
        previous = h.end;
        current = h.b;
    }
    buffer.length-previous == text.len-current && (exact || snapshot_text()[previous..] == text[current..])
}

fn unchanged(text: const u8[:], editor_revision: i64) -> bool {
    if buffer.length != text.len { return false; }
    if pending_revision == buffer.version && pending_changes.len > 0 &&
       editor_revision >= 0 && editor_revision == pending_editor_revision {
        var aligned = true;
        for h in pending_changes {
            if h.start != h.a || h.end != h.b { aligned = false; break; }
            for at in h.a..h.b { if snapshot_byte(at) != text[at] { return false; } }
        }
        if aligned { return true; }
    }
    snapshot_text() == text
}

fn load_snapshot(text: const u8[:], compact_at: i64) {
    hx::load_window(buffer.text_bytes,buffer.window,text,unix::document_limit());
    lsp::index_document(text,buffer.starts,compact_at);
    buffer.stored = text.len;
    buffer.length = text.len;
    buffer.rows = buffer.starts.len;
    buffer.compact_at = compact_at;
    buffer.behind = false;
}

fn apply_late() {
    var edits: hx::Edit[>..] = [];
    for h,i in buffer.late {
        let a = buffer.late_at[i];
        edits.push(hx::Edit { start:h.start, end:h.end, a:a, b:a+h.b-h.a });
    }
    let old = buffer.text_bytes[buffer.window.start..buffer.window.start+buffer.stored];
    let indexed = lsp::patch_rows(old,buffer.starts,buffer.rows,edits,buffer.late_data,buffer.compact_at);
    hx::move_edits(buffer.text_bytes,buffer.window,buffer.stored,edits,buffer.late_data,buffer.length-buffer.stored);
    buffer.stored = buffer.length;
    buffer.behind = false;
    if indexed { return; }
    var starts: i64[>..] = [];
    lsp::index_document(buffer.text_bytes[buffer.window.start..buffer.window.start+buffer.stored],starts,buffer.compact_at);
    while buffer.starts.len < starts.len { buffer.starts.push(0); }
    buffer.starts[..starts.len].move_from(starts);
    buffer.rows = starts.len;
}

fn refresh_snapshot(text: const u8[:], changes: const diff::Change[:], compact_at: i64 = 0) {
    if changes.len == 0 { load_snapshot(text,compact_at); return; }
    buffer.compact_at = compact_at;
    if !buffer.behind {
        buffer.late.clear();
        buffer.late.append(changes);
    } else {
        var edits: hx::Edit[>..] = [];
        var merged: diff::Change[>..] = [];
        for h in changes { edits.push(hx::Edit { start:h.start, end:h.end, a:h.a, b:h.b }); }
        compose_history(buffer.late,edits,merged);
        buffer.late.clear();
        buffer.late.append(merged);
    }
    buffer.late_data.clear();
    buffer.late_at.clear();
    for h in buffer.late {
        buffer.late_at.push(buffer.late_data.len);
        buffer.late_data.append(text[h.a..h.b]);
    }
    buffer.length = text.len;
    buffer.behind = true;
    if buffer.late_data.len > LATE_BYTES { apply_late(); }
}

fn begin_transaction(text: const u8[:], switched: bool, editor_revision: i64 = -1) {
    current_changes.clear();
    changed_from = -1;
    changed_to = -1;
    if !switched && valid_transaction(text, editor_revision) {
        changed_from = buffer.version;
        current_changes.append(pending_changes);
    }
    forget_transaction();
}

fn changes_since(version: i64) -> const diff::Change[:] {
    if changed_from == version && changed_to == buffer.version { return current_changes[..]; }
    current_changes[..0]
}
