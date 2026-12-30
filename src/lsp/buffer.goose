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
var current_changes: diff::Change[>..] = [];
var changed_from: i64 = -1;
var changed_to: i64 = -1;

fn forget_transaction() {
    pending_changes.clear();
    pending_revision = -1;
}

fn record_transaction(path: const u8[:], t: const hx::Transaction&) {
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
}

// A macro, a reload or history travel can change more than the recorded
// transaction before the next sync. Verify all retained regions, including
// the tail. The text of each replacement comes from the final snapshot.
fn valid_transaction(text: const u8[:]) -> bool {
    if pending_revision != buffer.version || pending_changes.len == 0 { return false; }
    var previous = 0;
    var current = 0;
    for h in pending_changes {
        if h.start < previous || h.end < h.start || h.end > buffer.text.len ||
           h.a < current || h.b < h.a || h.b > text.len ||
           !lsp::valid_boundary(buffer.text, h.start) || !lsp::valid_boundary(buffer.text, h.end) ||
           !lsp::valid_boundary(text, h.a) || !lsp::valid_boundary(text, h.b) ||
           buffer.text[previous..h.start] != text[current..h.a] { return false; }
        previous = h.end;
        current = h.b;
    }
    buffer.text[previous..] == text[current..]
}

fn begin_transaction(text: const u8[:], switched: bool) {
    current_changes.clear();
    changed_from = -1;
    changed_to = -1;
    if !switched && valid_transaction(text) {
        changed_from = buffer.version;
        current_changes.append(pending_changes);
    }
    forget_transaction();
}

fn changes_since(version: i64) -> const diff::Change[:] {
    if changed_from == version && changed_to == buffer.version { return current_changes[..]; }
    current_changes[..0]
}
