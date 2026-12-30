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
    version: i64 = 0,
    editor_revision: i64 = -1,
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
    tab_width: i64 = 4, spaces: bool = true,
    ranges: hx::Range[>..] = [],
    primary: i64 = 0, selecting: bool = false, count: i64 = 1,
}

var buffer = Buffer {};
var next_revision: i64 = 1;

inline fn snapshot_text() -> const u8[:] {
    return buffer.text_bytes[buffer.window.start..];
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
        if h.start < previous || h.end < h.start || h.end > snapshot_text().len ||
           h.a < current || h.b < h.a || h.b > text.len ||
           !lsp::valid_boundary(snapshot_text(), h.start) || !lsp::valid_boundary(snapshot_text(), h.end) ||
           !lsp::valid_boundary(text, h.a) || !lsp::valid_boundary(text, h.b) ||
           h.start-previous != h.a-current ||
           (!exact && snapshot_text()[previous..h.start] != text[current..h.a]) { return false; }
        previous = h.end;
        current = h.b;
    }
    snapshot_text().len-previous == text.len-current && (exact || snapshot_text()[previous..] == text[current..])
}

fn unchanged(text: const u8[:], editor_revision: i64) -> bool {
    if snapshot_text().len != text.len { return false; }
    if pending_revision == buffer.version && pending_changes.len == 1 &&
       editor_revision >= 0 && editor_revision == pending_editor_revision {
        let h = pending_changes[0];
        if h.start == h.a && h.end == h.b && h.end <= text.len {
            return snapshot_text()[h.start..h.end] == text[h.a..h.b];
        }
    }
    snapshot_text() == text
}

fn snapshot_edit(edits: const diff::Change[:]) -> hx::Edit {
    let first = edits[0];
    let last = edits[edits.len-1];
    hx::Edit { start:first.start, end:last.end, a:first.a, b:last.b }
}

fn patch_snapshot_rows(text: const u8[:], span: hx::Edit, compact_at: i64) -> bool {
    lsp::patch_rows(snapshot_text(),text,buffer.starts,span.start,span.end,span.b,compact_at,span.a)
}

fn refresh_snapshot(text: const u8[:], edits: const diff::Change[:], compact_at: i64 = 0) {
    if edits.len == 0 {
        hx::load_window(buffer.text_bytes,buffer.window,text,unix::document_limit());
        lsp::index_document(text,buffer.starts,compact_at);
        return;
    }
    let length = snapshot_text().len;
    let span = snapshot_edit(edits);
    if length >= hx::LARGE_DOCUMENT && edits.len > 1 && span.end-span.start > length/2 {
        // Preserve the same long unchanged middle as the active document.
        // Adjust the right end first, leaving the left coordinates intact.
        for i in 1..edits.len {
            if edits[i].start-edits[i-1].end > length/2 {
                let left = snapshot_edit(edits[..i]);
                let right = snapshot_edit(edits[i..]);
                if !patch_snapshot_rows(text,right,compact_at) || !patch_snapshot_rows(text,left,compact_at) {
                    lsp::index_document(text,buffer.starts,compact_at);
                }
                hx::replace_edits(buffer.text_bytes,buffer.window,[left,right],text,text.len-length);
                return;
            }
            if edits[i].end >= length/2 { break; }
        }
    }
    if !patch_snapshot_rows(text,span,compact_at) { lsp::index_document(text,buffer.starts,compact_at); }
    hx::replace_span(buffer.text_bytes,buffer.window,span.start,span.end,text[span.a..span.b]);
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
