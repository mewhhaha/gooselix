// helix-term/src/commands.rs and helix-view/src/handlers/lsp.rs.
// Keep picker positions in the server's units. Edits can move or filter
// the independent in-buffer diagnostics without changing these rows.
namespace svc;

import binary;
import os;
import stdx.byte_lanes;
import lsp.incoming;
import lsp.storage;
import lsp_types.lib;
import stdx.order;
import platform.linux;

struct DiagnosticRow {
    range: lsp::Range,
    level: i64,
    first: i64, message: i64, end: i64,
}

struct ReportRows {
    rows: svc_pool::Span = svc_pool::Span {},
    data: svc_pool::Span = svc_pool::Span {},
}

// Reuse is a fallback when a second allocation would exceed the arena.
// Wait for publication to replace the old allocation, without retrying
// a failed reservation on every subsequent merge turn.
enum TableState { Preparing, Ready, Reuse }

enum LabelPart { Start, Source, Code, Message }

// Offsets only. The reader retains the decoded node across turns, and a
// canceled frame discards these offsets along with the unpublished rows.
struct PendingLabel {
    part: LabelPart = LabelPart.Start, pos: i64 = 0,
    first: i64 = 0, message: i64 = 0, first_line: bool = true,
}

root struct DiagnosticTable {
    label: PendingLabel = PendingLabel {},
    rows: DiagnosticRow[>..] = [],
    data: u8[>..] = [],
    pending: ReportRows = ReportRows {},
    raw: svc_pool::Span = svc_pool::Span {},
    raw_state: TableState = TableState.Preparing,
    ticket: i64 = 0,
    state: TableState = TableState.Preparing,
}

var report_bytes = slice_pool<u8> {};
var report_rows = slice_pool<DiagnosticRow> {};
var report_labels = slice_pool<u8> {};
var staged_table = DiagnosticTable {};
var staged_row_order = ordering::Order {};

fn release_report_rows(rows: ReportRows&) {
    svc_pool::release(report_rows, rows.rows);
    svc_pool::release(report_labels, rows.data);
}

fn reset_staged_table(ticket: i64) {
    let t .= staged_table;
    release_report_rows(t.pending);
    svc_pool::release(report_bytes, t.raw);
    t.raw_state = TableState.Preparing;
    t.ticket = ticket;
    t.label = PendingLabel {};
    t.rows.clear();
    t.data.clear();
    t.state = TableState.Preparing;
    ordering::reset(staged_row_order);
}

fn discard_table(ticket: i64) {
    if ticket > 0 && staged_table.ticket == ticket { reset_staged_table(0); }
}

// Copy ordinary UTF-8 runs intact. A message hides everything after
// the first newline in the picker while keeping it available for search.
// No other control byte may create a new row or column.
fn clean_label(out: u8[>..]&, value: const u8[:], label: PendingLabel&) {
    var first = 0;
    var at = 0;
    while at < value.len {
        if at + 8 <= value.len {
            let word = binary::u64le(value, at);
            let mask = lanes::control(word) | lanes::zero(word ^ 0x7f7f7f7f7f7f7f7f);
            if mask == 0 { at += 8; continue; }
            at += ctz(mask) / 8;
        }
        let c = value[at];
        if c >= 32 && c != 127 { at++; continue; }
        if at > first { out.append(value[first..at]); }
        at++;
        first = at;
        if label.part == LabelPart.Message {
            if c == '\t' || c == '\r' { continue; }
            if c == '\n' && label.first_line {
                label.first_line = false;
                out.push('\r');
                continue;
            }
        }
        // Byte 1 takes no cells, like other control characters.
        out.push(if c == '\n' { ' ' } else { 1 });
    }
    if at > first { out.append(value[first..at]); }
}

fn label_field(out: u8[>..]&, value: const u8[:]) {
    var label = PendingLabel {};
    clean_label(out, value, label);
}

fn label_until(t: DiagnosticTable&, value: const u8[:], deadline_ns: i64) -> bool {
    while t.label.pos < value.len {
        let start = t.label.pos;
        let end = min(start + incoming::QUANTUM, value.len);
        clean_label(t.data, value[start..end], t.label);
        t.label.pos = end;
        if end < value.len && deadline_ns >= 0 && clock_ns() >= deadline_ns { return false; }
    }
    t.label.pos = 0;
    true
}

// DiagnosticSeverity is an open signed 32-bit type. A zero from a
// server is distinct from an absent severity in the Rust picker.
const MISSING_LEVEL: i64 = -2147483649;

fn add_diagnostic_row(t: DiagnosticTable&, node: json::WireNode?, deadline_ns: i64 = -1) -> svc_pool::Copy {
    let r = lsp::read_range(json::member(node, "range"));
    if r.start.line < 0 || r.start.character < 0 || r.end.line < 0 || r.end.character < 0 {
        return svc_pool::Copy.Ready;
    }
    let level = rpc::integer(node, "severity", MISSING_LEVEL);
    // A picker cell shows one line. Only the message keeps the rest to search.
    let source, _, _ = split_once(rpc::string(node, "source"), '\n');
    let number .= json::member(node, "code");
    let text, string = json::as_string(number);
    let code, _, _ = split_once(text, '\n');
    let value = rpc::string(node, "message");
    if t.label.part == LabelPart.Start {
        let limit = unix::document_limit();
        if t.rows.len >= limit / 64 || source.len + code.len + value.len + 32 > limit - t.data.len {
            return svc_pool::Copy.NoSpace;
        }
        t.label = PendingLabel { part: LabelPart.Source, first: t.data.len, .. };
        t.data.append(match level { 1 => "ERROR", 2 => "WARN", 3 => "INFO", 4 => "HINT", _ => "", });
        t.data.push('\t');
    }
    if t.label.part == LabelPart.Source {
        if !label_until(t, source, deadline_ns) { return svc_pool::Copy.Pending; }
        t.data.push('\t');
        t.label.part = LabelPart.Code;
    }
    if t.label.part == LabelPart.Code {
        if string {
            if !label_until(t, code, deadline_ns) { return svc_pool::Copy.Pending; }
        } else if rpc::nonnull(number) { format(t.data, rpc::number(number)); }
        t.data.push('\t');
        t.label.part = LabelPart.Message;
        t.label.message = t.data.len;
    }
    if !label_until(t, value, deadline_ns) { return svc_pool::Copy.Pending; }
    t.rows.push(DiagnosticRow { r, level, t.label.first, t.label.message, t.data.len });
    t.label.part = LabelPart.Start;
    svc_pool::Copy.Ready
}

fn diagnostic_rank(level: i64) -> i64 { if level == MISSING_LEVEL { 4 } else { level } }

fn row_before(a: DiagnosticRow, b: DiagnosticRow) -> bool {
    let left = diagnostic_rank(a.level);
    let right = diagnostic_rank(b.level);
    if left != right { return left < right; }
    if a.level != b.level { return a.level == MISSING_LEVEL; }
    if a.range.start.line != b.range.start.line { return a.range.start.line < b.range.start.line; }
    a.range.start.character < b.range.start.character
}

fn order_rows(t: DiagnosticTable&, order: ordering::Order&, deadline_ns: i64) -> bool {
    ordering::stable_until(t.rows[..], order, deadline_ns) { a, b => row_before(a, b) }
}

// Copy large tables in the same time slices as the diagnostic decoder.
// An older report can occupy the space we need. In that case defer the
// copy until the update can safely replace the previous allocation.
fn stage_report_rows(deadline_ns: i64) -> bool {
    let t .= staged_table;
    if t.state != TableState.Preparing { return true; }
    if !order_rows(t, staged_row_order, deadline_ns) { return false; }
    let limit = unix::document_limit();
    let rows = svc_pool::copy_until(report_rows, t.pending.rows, t.rows, 1024, limit / 64, deadline_ns);
    if rows == svc_pool::Copy.Pending { return false; }
    if rows == svc_pool::Copy.NoSpace {
        release_report_rows(t.pending);
        t.state = TableState.Reuse;
        return true;
    }
    let bytes = svc_pool::copy_until(report_labels, t.pending.data, t.data, 131072, limit, deadline_ns);
    if bytes == svc_pool::Copy.Pending { return false; }
    if bytes == svc_pool::Copy.NoSpace {
        release_report_rows(t.pending);
        t.state = TableState.Reuse;
        return true;
    }
    t.state = TableState.Ready;
    true
}

fn rows_fit(t: const DiagnosticTable&, old: ReportRows) -> bool {
    if t.state == TableState.Ready { return true; }
    let limit = unix::document_limit();
    pooled::fits(report_rows, t.rows.len, limit / 64, old.rows.at, old.rows.capacity) &&
    pooled::fits(report_labels, t.data.len, limit, old.data.at, old.data.capacity)
}

fn publish_rows(t: DiagnosticTable&, old: ReportRows) -> ReportRows {
    var rows = old;
    if t.state == TableState.Ready {
        release_report_rows(rows);
        rows = t.pending;
        t.pending = ReportRows {};
        t.state = TableState.Preparing;
    } else {
        let limit = unix::document_limit();
        // Preflight used these exact sizes and spans.
        assert(svc_pool::reserve(report_rows, rows.rows, t.rows.len, limit / 64));
        assert(svc_pool::reserve(report_labels, rows.data, t.data.len, limit));
        svc_pool::replace(report_rows, rows.rows, t.rows);
        svc_pool::replace(report_labels, rows.data, t.data);
    }
    rows
}
