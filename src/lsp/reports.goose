// helix-view/src/handlers/lsp.rs. Preserve the server's original positions
// separately from the byte ranges mapped through unsaved document edits.
// Closed files do not need to be opened or decoded to populate a picker.
namespace svc;

import lsp.documents;
import lsp_types.document_diagnostic;
import slice_pool;

struct Report {
    server: i64, encoding: lsp::OffsetEncoding,
    file: i64, identifier: i64, body: i64, end: i64, counts: i64[4],
}

var report_bytes = slice_pool<u8> {};
var reports: Report[>..] = [];
var diagnostics = diagnostic::Diagnostics {};
var report_totals: i64[4] = [0; 4];
var report_revision: i64 = 0;

fn workspace_diagnostics() -> i64[4] { report_totals }

fn report_file(d: Report) -> const u8[:] { report_bytes.items[d.file..d.identifier] }
fn report_identifier(d: Report) -> const u8[:] { report_bytes.items[d.identifier..d.body] }
fn report_body(d: Report) -> const u8[:] { report_bytes.items[d.body..d.end] }

fn release_report(d: Report) {
    for count, i in d.counts { report_totals[i] -= count; }
    report_revision++;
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

fn same_source(previous: json::Node?, current: json::Node?, source: const u8[:]) -> bool {
    var before: ReportItem[>..] = [];
    var after: ReportItem[>..] = [];
    source_items(previous, source, before);
    source_items(current, source, after);
    if before.len != after.len { return false; }
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    for old, i in before {
        let next = after[i];
        if old.severity != next.severity || lsp::read_range(json::member(old.node, "range")) !=
           lsp::read_range(json::member(next.node, "range")) { return false; }
        for key in ["code", "codeDescription", "message", "tags", "relatedInformation", "data"] {
            a.clear();
            b.clear();
            rpc::value(a, json::member(old.node, key));
            rpc::value(b, json::member(next.node, key));
            if a != b { return false; }
        }
    }
    true
}

fn update_report(file: const u8[:], server: i64, identifier: const u8[:], encoding: lsp::OffsetEncoding,
                 items: json::Node?, persistent: const u8[:], unchanged: u8[>..]&) {
    var bytes: u8[>..] = [];
    bytes.append(file);
    bytes.append(identifier);
    let at = bytes.len;
    if rpc::first(items) != null { rpc::value(bytes, items); }
    var index = -1;
    for d, i in reports {
        if d.server != server || report_file(d) != file || report_identifier(d) != identifier { continue; }
        if report_body(d) == bytes[at..] && d.encoding == encoding {
            unchanged.append(persistent);
            return;
        }
        if persistent.len != 0 && bytes.len != at && d.encoding == encoding {
            var nodes: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let old, err = json::parse(report_body(d), nodes, decoded);
            if err.len == 0 {
                for name in split(persistent, 0) {
                    if name.len == 0 || !same_source(old, items, name) { continue; }
                    if unchanged.len != 0 { unchanged.push(0); }
                    unchanged.append(name);
                }
            }
        }
        release_report(d);
        index = i;
        break;
    }
    if at == bytes.len {
        if index >= 0 {
            reports[index] = reports[reports.len - 1];
            reports.pop_n(1);
        }
        return;
    }
    let saved = alloc_copy(report_bytes, bytes[..]);
    let offset = report_bytes.items.range_index(saved);
    var counts: i64[4] = [0; 4];
    var node .= rpc::first(items);
    while node {
        let severity = rpc::integer(node, "severity");
        counts[if severity >= 1 && severity <= 3 { severity - 1 } else { 3 }]++;
        node .= node.next;
    }
    for count, i in counts { report_totals[i] += count; }
    report_revision++;
    let d = Report { server, encoding, offset, offset + file.len, offset + at, offset + bytes.len, counts };
    if index < 0 { reports.push(d); } else { reports[index] = d; }
}

fn restore_diagnostics(index: i64, text: const u8[:]) {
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
