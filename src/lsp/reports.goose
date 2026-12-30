// helix-view/src/handlers/lsp.rs. Preserve the server's original positions
// separately from the byte ranges mapped through unsaved document edits.
// Closed files do not need to be opened or decoded to populate a picker.
namespace svc;

import lsp.documents;
import lsp.diagnostic_rows;
import lsp_types.document_diagnostic;
import slice_pool;
import stdx.pool;
import lsp.incoming;

struct Report {
    server: i64, encoding: lsp::OffsetEncoding,
    file: i64, identifier: i64, body: i64, end: i64, counts: i64[4], generation: i64,
    table: ReportRows,
}

var reports: Report[>..] = [];
// A large frame builds a new provider list in isolation. If another
// provider also contributes records, build their merge in the third arena.
// Publication only swaps indices, so readers never see partial results.
var primary_records = diagnostic::Diagnostics {};
var pending_records = diagnostic::Diagnostics {};
var combined_records = diagnostic::Diagnostics {};
var current_arena = 0;
var staged_arena = 1;
var merged_arena = 2;
var mapped_revision = 0;

fn records_in(arena: i64) -> diagnostic::Diagnostics& {
    if arena == 0 { return primary_records; }
    if arena == 1 { return pending_records; }
    combined_records
}

fn diagnostic_records() -> diagnostic::Diagnostics& { records_in(current_arena) }
fn pending_diagnostics() -> diagnostic::Diagnostics& { records_in(staged_arena) }
fn combined_diagnostics() -> diagnostic::Diagnostics& { records_in(merged_arena) }

fn edit_diagnostics() -> diagnostic::Diagnostics& {
    mapped_revision++;
    diagnostic_records()
}

var report_totals: i64[4] = [0; 4];
var report_revision: i64 = 0;
var large_reports = 0;

fn workspace_diagnostics() -> i64[4] { report_totals }

fn report_file(d: Report) -> const u8[:] { report_bytes.items[d.file..d.identifier] }
fn report_identifier(d: Report) -> const u8[:] { report_bytes.items[d.identifier..d.body] }
fn report_body(d: Report) -> const u8[:] { report_bytes.items[d.body..d.end] }

fn report_for(file: const u8[:], server: i64, identifier: const u8[:]) -> i64 {
    for d, i in reports {
        if d.server == server && report_file(d) == file && report_identifier(d) == identifier { return i; }
    }
    -1
}

fn release_report(d: Report) {
    if d.end - d.body >= incoming::THRESHOLD { large_reports--; }
    for count, i in d.counts { report_totals[i] -= count; }
    report_revision++;
    var table = d.table;
    release_report_rows(table);
    free_slice(report_bytes, report_bytes.items[d.file..d.end]);
}

fn remove_reports(server: i64) {
    var count = 0;
    for d in reports {
        if server == -1 || d.server == server { release_report(d); continue; }
        reports[count] = d;
        count++;
    }
    reports.pop_n(reports.len - count);
}

fn remove_file_reports(file: const u8[:]) {
    var count = 0;
    for d in reports {
        if report_file(d) == file { release_report(d); continue; }
        reports[count] = d;
        count++;
    }
    reports.pop_n(reports.len - count);
}

fn remove_document_diagnostics(file: const u8[:]) {
    let diagnostics .= edit_diagnostics();
    var count = 0;
    for entry in diagnostics.entries {
        if diagnostic::field(diagnostics, entry.path) == file { continue; }
        diagnostics.entries[count] = entry;
        count++;
    }
    diagnostics.entries.pop_n(diagnostics.entries.len - count);
    if count == 0 { diagnostics.data.clear(); }
}

// Rust compares the complete sequence for each persistent source after a
// stable sort by optional severity and start. Keep wire order for ties.
struct ReportItem {
    severity: i64, row: i64, col: i64, index: i64, node: json::Node?,
}

fn source_items(items: json::Node?, source: const u8[:], out: ReportItem[>..]&) {
    var item .= rpc::first(items);
    while item {
        if rpc::string(item, "source") == source {
            let r = lsp::read_range(json::member(item, "range"));
            out.push(ReportItem { rpc::integer(item, "severity"), r.start.line, r.start.character, out.len, item });
        }
        item .= item.next;
    }
    sort(out) { a, b =>
        if a.severity != b.severity { a.severity < b.severity }
        else if a.row != b.row { a.row < b.row }
        else if a.col != b.col { a.col < b.col }
        else { a.index < b.index }
    };
}

fn same_diagnostic(old: json::Node?, current: json::Node?) -> bool {
    if rpc::integer(old, "severity") != rpc::integer(current, "severity") ||
       lsp::read_range(json::member(old, "range")) != lsp::read_range(json::member(current, "range")) {
        return false;
    }
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    for key in ["code", "codeDescription", "message", "tags", "relatedInformation", "data"] {
        let before .= json::member(old, key);
        let after .= json::member(current, key);
        if !rpc::nonnull(before) && !rpc::nonnull(after) { continue; }
        let left, left_string = json::as_string(before);
        let right, right_string = json::as_string(after);
        if left_string || right_string {
            if !left_string || !right_string || left != right { return false; }
            continue;
        }
        a.clear();
        b.clear();
        rpc::value(a, before);
        rpc::value(b, after);
        if a != b { return false; }
    }
    true
}

fn same_source(previous: json::Node?, current: json::Node?, source: const u8[:]) -> bool {
    var before: ReportItem[>..] = [];
    var after: ReportItem[>..] = [];
    source_items(previous, source, before);
    source_items(current, source, after);
    if before.len != after.len { return false; }
    for old, i in before {
        if !same_diagnostic(old.node, after[i].node) { return false; }
    }
    true
}

fn report_level(item: json::Node?) -> i64 {
    let level = rpc::integer(item, "severity");
    if level >= 1 && level <= 3 { level - 1 } else { 3 }
}

// Reserve the path, identifier and exact wire array as a single run.
// Another client may publish between turns. If space is tight, publication
// can still try reusing the old report once every other check has passed.
fn stage_report_body(file: const u8[:], identifier: const u8[:], body: const u8[:], deadline_ns: i64) -> bool {
    let t .= staged_table;
    if t.raw_state != TableState.Preparing { return true; }
    let size = file.len + identifier.len + body.len;
    var start = 0;
    for part in [file, identifier, body] {
        let copy = svc_pool::copy_part(report_bytes, t.raw, part, start, size, 131072,
                                       unix::document_limit(), deadline_ns);
        if copy == svc_pool::Copy.Pending { return false; }
        if copy == svc_pool::Copy.NoSpace {
            svc_pool::release(report_bytes, t.raw);
            t.raw_state = TableState.Reuse;
            return true;
        }
        start += part.len;
    }
    t.raw_state = TableState.Ready;
    true
}

// Publication is separate from preparing a response. Counts, picker data
// and mapped ranges become visible on the same editor turn. Keep a complete
// earlier report if the new one cannot fit the shared storage arena.
fn install_report(file: const u8[:], server: i64, identifier: const u8[:], encoding: lsp::OffsetEncoding,
                  items: json::Node?, persistent: const u8[:], unchanged: u8[>..]&,
                  body: const u8[:], counts: i64[4], table: DiagnosticTable&, checked: bool = false) -> bool {
    let prefix = file.len + identifier.len;
    let size = prefix + body.len;
    let index = report_for(file, server, identifier);
    var offset = 0;
    var old = 0;
    if index >= 0 {
        let d = reports[index];
        if !checked && d.encoding == encoding && report_body(d) == body {
            unchanged.append(persistent);
            return true;
        }
        if persistent.len != 0 && body.len > 0 && d.encoding == encoding {
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let previous, err = json::parse(report_body(d), nodes, decoded);
            if err.len == 0 {
                for name in split(persistent, 0) {
                    if name.len == 0 || !same_source(previous, items, name) { continue; }
                    if unchanged.len != 0 { unchanged.push(0); }
                    unchanged.append(name);
                }
            }
        }
        offset = d.file;
        old = d.end - offset;
    }
    if body.len == 0 {
        if index >= 0 {
            release_report(reports[index]);
            reports[index] = reports[reports.len - 1];
            reports.pop_n(1);
        }
        return true;
    }
    if index < 0 && reports.len >= unix::document_limit() / 144 { return false; }
    let old_rows = if index < 0 { ReportRows {} } else { reports[index].table };
    if !rows_fit(table, old_rows) { return false; }
    if table.raw_state == TableState.Ready {
        assert(table.raw.len == size && table.raw.capacity == size);
        if old > 0 { free_slice(report_bytes, report_bytes.items[offset..offset + old]); }
        offset = table.raw.at;
        table.raw = svc_pool::Span {};
        table.raw_state = TableState.Preparing;
    } else {
        offset = pooled::replace_bytes(report_bytes, offset, old, [file, identifier, body], unix::document_limit());
        if offset < 0 { return false; }
    }
    if index >= 0 {
        if reports[index].end - reports[index].body >= incoming::THRESHOLD { large_reports--; }
        for count, i in reports[index].counts { report_totals[i] -= count; }
    }
    for count, i in counts { report_totals[i] += count; }
    report_revision++;
    if body.len >= incoming::THRESHOLD { large_reports++; }
    let d = Report { server, encoding, offset, offset + file.len, offset + prefix, offset + size,
                     counts, report_revision, publish_rows(table, old_rows) };
    if index < 0 { reports.push(d); } else { reports[index] = d; }
    true
}

fn update_report(file: const u8[:], server: i64, identifier: const u8[:], encoding: lsp::OffsetEncoding,
                 items: json::Node?, persistent: const u8[:], unchanged: u8[>..]&) -> bool {
    var bytes: u8[>..] = [];
    var table = DiagnosticTable {};
    var node .= rpc::first(items);
    if node { rpc::value(bytes, items); }
    var counts: i64[4] = [0; 4];
    var compare = false;
    while node {
        counts[report_level(node)]++;
        if add_diagnostic_row(table, node) != svc_pool::Copy.Ready { return false; }
        if !compare && persistent.len > 0 && diagnostic::includes(persistent, rpc::string(node, "source")) {
            compare = true;
        }
        node .= node.next;
    }
    var order = ordering::Order {};
    let _ = order_rows(table, order, -1);
    install_report(file, server, identifier, encoding, items, if compare { persistent } else { "" },
                   unchanged, bytes, counts, table)
}

fn restore_diagnostics(index: i64, text: const u8[:]) {
    let diagnostics .= edit_diagnostics();
    if reports.len == 0 || !documents[index].servers { return; }
    let document = documents[index];
    let path = stored(document.file);
    var starts: i64[>..] = [];
    for d in reports {
        if report_file(d) != path { continue; }
        if starts.len == 0 { lsp::index_document(text, starts); }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let items, err = json::parse(report_body(d), nodes, decoded);
        if err.len != 0 { continue; }
        let doc = lsp::Document { text, starts, d.encoding };
        lsp::diagnostics(items, doc, path, d.server, report_identifier(d), diagnostics, document.severity);
    }
}
