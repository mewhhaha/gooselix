// The active document snapshot is shared by the LSP, DAP and Git handlers.
// Version numbers are monotonic across file switches as well as local edits.
namespace svc;

import lsp.lib;
import core.transaction;

root struct Buffer {
    path: u8[>..] = [], uri: u8[>..] = [], language: u8[>..] = [], cwd: u8[>..] = [],
    text: u8[>..] = [], starts: i64[>..] = [],
    version: i64 = 0,
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
    tab_width: i64 = 4, spaces: bool = true,
    ranges: hx::Range[>..] = [],
    primary: i64 = 0, selecting: bool = false, count: i64 = 1,
}

var buffer = Buffer {};
var next_revision: i64 = 1;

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
        if h.start < previous || h.end < h.start || h.end > buffer.text.len ||
           h.a < current || h.b < h.a || h.b > text.len ||
           !lsp::valid_boundary(buffer.text, h.start) || !lsp::valid_boundary(buffer.text, h.end) ||
           !lsp::valid_boundary(text, h.a) || !lsp::valid_boundary(text, h.b) ||
           h.start-previous != h.a-current ||
           (!exact && buffer.text[previous..h.start] != text[current..h.a]) { return false; }
        previous = h.end;
        current = h.b;
    }
    buffer.text.len-previous == text.len-current && (exact || buffer.text[previous..] == text[current..])
}

fn unchanged(text: const u8[:], editor_revision: i64) -> bool {
    if buffer.text.len != text.len { return false; }
    if pending_revision == buffer.version && pending_changes.len == 1 &&
       editor_revision >= 0 && editor_revision == pending_editor_revision {
        let h = pending_changes[0];
        if h.start == h.a && h.end == h.b && h.end <= text.len {
            return buffer.text[h.start..h.end] == text[h.a..h.b];
        }
    }
    buffer.text == text
}

fn refresh_snapshot(text: const u8[:], edits: const diff::Change[:], compact_at: i64 = 0) {
    if edits.len == 0 {
        buffer.text.clear();
        buffer.text.append(text);
        lsp::index_document(text,buffer.starts,compact_at);
        return;
    }
    let start = edits[0].start;
    let last = edits[edits.len-1];
    let end = last.b;
    let n = buffer.text.len;
    if !lsp::patch_rows(buffer.text,text,buffer.starts,start,last.end,end,compact_at) {
        lsp::index_document(text,buffer.starts,compact_at);
    }
    // Preserve the unchanged prefix and shift the suffix only once.
    // In particular, appending near EOF never copies the rest of the file.
    if last.end == n {
        buffer.text.pop_n(n-start);
        buffer.text.append(text[start..]);
        return;
    }
    if text.len > n { buffer.text.resize(text.len,0); }
    if end != last.end { buffer.text[end..text.len].move_from(buffer.text[last.end..n]); }
    if text.len < n { buffer.text.pop_n(n-text.len); }
    buffer.text[start..end].move_from(text[start..end]);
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
