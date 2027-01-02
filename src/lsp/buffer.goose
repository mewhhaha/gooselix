// The active document snapshot is shared by the LSP, DAP and Git handlers.
// Version numbers are monotonic across file switches as well as local edits.
namespace svc;

import lsp.documents;
import lsp.lib;
import core.live_text;
import platform.linux;
import stdx.bytes;

root struct Buffer {
    path: u8[>..] = [], uri: u8[>..] = [], language: u8[>..] = [], cwd: u8[>..] = [],
    // While LIVE, the snapshot is the editor's own text without the
    // pending changes. COPY holds it otherwise, and once COPIED.
    live: bool = false, copied: bool = false, copy: u8[>..] = [],
    // Where the snapshot still is after another text became the active one.
    slot: i64 = -1,
    // There were too many pending changes to keep.
    lost: bool = false,
    // Something in the document follows the single steps of an edit.
    annotated: bool = true,
    length: i64 = 0,
    // The first ROWS entries are the line index without ROW_CHANGES.
    // It is built when something first asks for a row.
    starts: i64[>..] = [], rows: i64 = 0, compact_at: i64 = 0,
    rows_behind: bool = false, breaks_removed: bool = false, row_changes: diff::Change[>..] = [],
    version: i64 = 0,
    editor_revision: i64 = -1,
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
    tab_width: i64 = 4, spaces: bool = true,
    ranges: hx::Range[>..] = [],
    primary: i64 = 0, selecting: bool = false, count: i64 = 1,
}

// Every further change before a sync copies the removed bytes again.
let MAX_REMOVED = 1024*1024;
var buffer = Buffer {};
var next_revision: i64 = 1;

// The changes between the snapshot and the editor's text, with the bytes
// that they removed.
root struct Pending {
    changes: diff::Change[>..] = [],
    removed: u8[>..] = [], removed_at: i64[>..] = [],
}
var pending = Pending {};

// The edit between the last two versions. Without EXACT, comparing the
// texts found one change that covers it.
root struct Delta {
    from: i64 = -1, to: i64 = -1,
    exact: bool = false,
    changes: diff::Change[>..] = [],
    removed: u8[>..] = [],
}
var delta = Delta {};

// The pending changes as separate transactions. Annotations move through
// each of them, which can end elsewhere than moving through their sum.
struct EditStep { first: i64, past: i64, length: i64 }
let MAX_STEPS = 64;
root struct EditSteps {
    list: EditStep[>..] = [], edits: hx::Edit[>..] = [], data: u8[>..] = [],
    lost: bool = false,
}
var steps = EditSteps {};

// Callers can hold this slice while they read the rows, so copying and
// indexing may only extend the arrays.
inline fn snapshot_text() -> const u8[:] {
    if buffer.slot >= 0 { return hx::slot_text(buffer.slot); }
    if !buffer.live || buffer.copied { return buffer.copy[..]; }
    if pending.changes.len == 0 { return hx::live_text(); }
    copy_snapshot();
    buffer.copy[..]
}

// The start of the snapshot with all of the line of AT, which costs less
// in a large text.
inline fn snapshot_through(at: i64) -> const u8[:] {
    if buffer.live && !buffer.copied && pending.changes.len == 0 { return hx::text_through(hx::live, at); }
    snapshot_text()
}

inline fn snapshot_rows() -> const i64[:] {
    if buffer.rows == 0 || buffer.rows_behind { index_rows(); }
    buffer.starts[..buffer.rows]
}

fn removed_bytes(i: i64) -> const u8[:] {
    let a = pending.removed_at[i];
    pending.removed[a..a+pending.changes[i].end-pending.changes[i].start]
}

fn copy_snapshot() {
    var at = 0;
    for h, i in pending.changes {
        hx::append_range(hx::live, at, h.a, buffer.copy);
        buffer.copy.append(removed_bytes(i));
        at = h.b;
    }
    hx::append_range(hx::live, at, hx::live.size, buffer.copy);
    buffer.copied = true;
}

inline fn live_byte(at: i64) -> u8 {
    if at < hx::live.front { hx::slot_bytes(hx::live.slot)[hx::live.start+at] } else { hx::text_between(hx::live, at, at+1)[0] }
}

// As lsp::valid_boundary.
inline fn splits(before: u8, ch: u8) -> bool { (ch & 192) == 128 || (ch == '\n' && before == '\r') }

fn live_boundary(at: i64) -> bool {
    at == 0 || at == hx::live.size || !splits(live_byte(at-1), live_byte(at))
}

// The same in the snapshot, next to pending change I.
fn snapshot_boundary(i: i64, at: i64) -> bool {
    if at == 0 || at == buffer.length { return true; }
    let h = pending.changes[i];
    let ch = if at < h.end { pending.removed[pending.removed_at[i]+at-h.start] } else { live_byte(h.b+at-h.end) };
    let before = if at > h.start { pending.removed[pending.removed_at[i]+at-h.start-1] } else { live_byte(h.a-1) };
    !splits(before, ch)
}

fn revision() -> i64 {
    let v = next_revision;
    next_revision++;
    v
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
        if j < edits.len { lo = min(lo, edits[j].start); }
        let start = lo+old_shift;
        let a = lo+new_shift;
        var hi = lo;
        loop {
            if i < prior.len && prior[i].a <= hi {
                let left = prior[i];
                old_shift += left.end-left.start-(left.b-left.a);
                hi = max(hi, left.b);
                i++;
            } else if j < edits.len && edits[j].start <= hi {
                let right = edits[j];
                new_shift += right.b-right.a-(right.end-right.start);
                hi = max(hi, right.end);
                j++;
            } else { break; }
        }
        let end = hi+old_shift;
        let b = hi+new_shift;
        if start != end || a != b { out.push(diff::Change { start, end, a, b }); }
    }
}

// Keep the bytes that CHANGES remove from the snapshot. The editor's text
// contains the pending changes, which the new ones extend.
fn keep_removed(changes: const diff::Change[:]) {
    var bytes: u8[>..] = [];
    var starts: i64[>..] = [];
    var j = 0;
    var shift = 0;
    for h in changes {
        starts.push(bytes.len);
        var at = h.start;
        loop {
            while j < pending.changes.len && pending.changes[j].end <= at {
                shift = pending.changes[j].b-pending.changes[j].end;
                j++;
            }
            if at >= h.end { break; }
            var stop = h.end;
            if j < pending.changes.len && pending.changes[j].start <= at {
                stop = min(stop, pending.changes[j].end);
                bytes.append(removed_bytes(j)[at-pending.changes[j].start..stop-pending.changes[j].start]);
            } else {
                if j < pending.changes.len { stop = min(stop, pending.changes[j].start); }
                hx::append_range(hx::live, at+shift, stop+shift, bytes);
            }
            at = stop;
        }
    }
    pending.removed.clear();
    pending.removed.append(bytes);
    pending.removed_at.clear();
    pending.removed_at.append(starts);
}

fn record_step(length: i64, t: const hx::Transaction&) {
    if steps.lost { return; }
    if !buffer.annotated || steps.list.len == MAX_STEPS || steps.data.len+t.data.len > MAX_REMOVED {
        forget_steps();
        steps.lost = true;
        return;
    }
    let first = steps.edits.len;
    let data = steps.data.len;
    steps.data.append(t.data);
    var size = length;
    for e in t.edits {
        steps.edits.push(hx::Edit { start: e.start, end: e.end, a: e.a+data, b: e.b+data });
        size += e.b-e.a-(e.end-e.start);
    }
    steps.list.push(EditStep { first, steps.edits.len, size });
}

fn forget_steps() {
    steps.list.clear();
    steps.edits.clear();
    steps.data.clear();
    steps.lost = false;
}

// The editor calls this before every change of its text. A command can
// make many of them before the next sync.
fn record_change(t: const hx::Transaction&) {
    if t.edits.len > 0 { keep_shared(hx::live.slot); }
    if !buffer.live || buffer.lost || t.edits.len == 0 { return; }
    var merged: diff::Change[>..] = [];
    compose_history(pending.changes, t.edits, merged);
    if merged.len > unix::document_limit()/32 || (pending.changes.len > 0 && pending.removed.len > MAX_REMOVED) {
        if !buffer.copied { copy_snapshot(); }
        pending.changes.clear();
        forget_steps();
        buffer.lost = true;
        return;
    }
    keep_removed(merged);
    pending.changes.clear();
    pending.changes.append(merged);
    record_step(hx::live.size, t);
}

// The editor calls this before another document becomes active. The text of
// this one stays in SLOT, unless that is negative.
fn detach_text(slot: i64) {
    if !buffer.live { return; }
    if slot >= 0 && !buffer.copied && pending.changes.len == 0 {
        buffer.slot = slot;
        hx::parked[slot].shared = true;
    } else if !buffer.copied { copy_snapshot(); }
    buffer.live = false;
}

// Before the text in a slot changes, copy the snapshots that are still there.
fn keep_shared(slot: i64) {
    if !hx::parked[slot].shared { return; }
    hx::parked[slot].shared = false;
    let text = hx::slot_text(slot);
    if buffer.slot == slot {
        buffer.copy.clear();
        buffer.copy.append(text);
        buffer.slot = -1;
    }
    for doc, i in documents { if doc.text.slot == slot { copy_text(i, text, unix::document_limit()); } }
}

// A protocol position cannot point into a CRLF. An edit that splits or
// joins one is found again by comparing the texts.
fn valid_changes() -> bool {
    if !buffer.live || buffer.lost || pending.changes.len == 0 { return false; }
    for h, i in pending.changes {
        if !snapshot_boundary(i, h.start) || !snapshot_boundary(i, h.end) ||
           !live_boundary(h.a) || !live_boundary(h.b) { return false; }
    }
    true
}

fn unchanged(text: const u8[:]) -> bool {
    buffer.length == text.len && bytes::same(snapshot_text(), text)
}

fn live_unchanged() -> bool {
    if buffer.length != hx::live.size { return false; }
    if !buffer.live || buffer.lost { return bytes::same(snapshot_text(), hx::live_text()); }
    var at = 0;
    var shift = 0;
    for h, i in pending.changes {
        if shift != 0 {
            let text = hx::live_text();
            if !bytes::same(text[at+shift..h.a], text[at..h.start]) { return false; }
        }
        if removed_bytes(i) != hx::text_between(hx::live, h.start, h.end) { return false; }
        at = h.end;
        shift = h.b-h.end;
    }
    true
}

fn index_rows() {
    buffer.rows_behind = false;
    if buffer.rows > 0 {
        var edits: hx::Edit[>..] = [];
        for h in buffer.row_changes { edits.push(hx::Edit { start: h.start, end: h.end, a: h.a, b: h.b }); }
        let text = if edits.len > 0 { snapshot_through(edits[edits.len-1].b) } else { "" };
        if lsp::patch_rows(buffer.starts, buffer.rows, edits, text, buffer.breaks_removed,
                           buffer.compact_at) { return; }
    }
    var starts: i64[>..] = [];
    lsp::index_document(snapshot_text(), starts, buffer.compact_at);
    while buffer.starts.len < starts.len { buffer.starts.push(0); }
    buffer.starts[..starts.len].move_from(starts);
    buffer.rows = starts.len;
}

// Collect the changes until something reads the rows again.
fn follow_rows(changes: const diff::Change[:]) {
    if buffer.rows == 0 { return; }
    if changes.len == 0 { buffer.rows = 0; return; }
    if !buffer.rows_behind {
        buffer.row_changes.clear();
        buffer.breaks_removed = false;
    }
    if buffer.starts[0] < 0 {
        for h, i in changes {
            let old = if buffer.live && !buffer.lost { removed_bytes(i) } else { snapshot_text()[h.start..h.end] };
            for c in old { if c == '\n' || c == '\r' { buffer.breaks_removed = true; } }
        }
    }
    var edits: hx::Edit[>..] = [];
    for h in changes { edits.push(hx::Edit { start: h.start, end: h.end, a: h.a, b: h.b }); }
    var merged: diff::Change[>..] = [];
    compose_history(buffer.row_changes, edits, merged);
    buffer.row_changes.clear();
    buffer.row_changes.append(merged);
    buffer.rows_behind = true;
}

// The snapshot becomes TEXT, or the editor's own text if LIVE.
fn take_text(text: const u8[:], live: bool) {
    pending.changes.clear();
    forget_steps();
    pending.removed.clear();
    pending.removed_at.clear();
    buffer.copy.clear();
    if !live { buffer.copy.append(text); }
    buffer.live = live;
    buffer.slot = -1;
    buffer.copied = false;
    buffer.lost = false;
    buffer.length = if live { hx::live.size } else { text.len };
}

fn refresh_snapshot(text: const u8[:], changes: const diff::Change[:], compact_at: i64 = 0, live: bool = false) {
    buffer.compact_at = compact_at;
    follow_rows(changes);
    take_text(text, live);
}

// Every path to a new version starts here, and sets DELTA.TO at its end.
fn begin_transaction(switched: bool) {
    delta.from = if switched { -1 } else { buffer.version };
    delta.to = -1;
    delta.changes.clear();
    delta.removed.clear();
    delta.exact = !switched && valid_changes();
    if !delta.exact { return; }
    delta.changes.append(pending.changes);
    delta.removed.append(pending.removed);
}

fn compare_texts(from: i64, old: const u8[:], text: const u8[:]) {
    let change = lsp::single_change(old, text);
    delta.from = from;
    delta.to = -1;
    delta.exact = false;
    delta.changes.clear();
    delta.changes.push(change);
    delta.removed.clear();
    delta.removed.append(old[change.start..change.end]);
}

fn exact_changes() -> const diff::Change[:] { delta.changes[..if delta.exact { delta.changes.len } else { 0 }] }

fn changes_since(version: i64) -> const diff::Change[:] {
    delta.changes[..if delta.from == version && delta.to == buffer.version { delta.changes.len } else { 0 }]
}
