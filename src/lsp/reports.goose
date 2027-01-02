// helix-view/src/handlers/lsp.rs. Preserve the server's original positions
// separately from the byte ranges mapped through unsaved document edits.
// Closed files do not need to be opened or decoded to populate a picker.
namespace svc;

import lsp.documents;
import lsp.diagnostic_rows;
import lsp_types.document_diagnostic;
import slice_pool;
import dictionary;
import stdx.pool;
import stdx.token_list;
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
struct ReportArenas {
    current: i64 = 0,
    staged: i64 = 1,
    merged: i64 = 2,
    mapped: i64 = 0,
}
var arenas = ReportArenas {};

fn records_in(arena: i64) -> diagnostic::Diagnostics& {
    if arena == 0 { return primary_records; }
    if arena == 1 { return pending_records; }
    combined_records
}

// Typing leaves the entries behind it where they were. Readers that know
// diagnostic::Run can take them as they are.
fn live_diagnostics() -> diagnostic::Diagnostics& { records_in(arenas.current) }

fn diagnostic_records() -> diagnostic::Diagnostics& {
    let records .= live_diagnostics();
    diagnostic::settle(records);
    records
}

fn pending_diagnostics() -> diagnostic::Diagnostics& { records_in(arenas.staged) }
fn combined_diagnostics() -> diagnostic::Diagnostics& { records_in(arenas.merged) }

fn edit_diagnostics() -> diagnostic::Diagnostics& {
    arenas.mapped++;
    let records .= diagnostic_records();
    records.runs.clear();
    records
}

struct ReportCounts {
    totals: i64[4] = [0; 4],
    revision: i64 = 0,
    large: i64 = 0,
}
var report_counts = ReportCounts {};

fn workspace_diagnostics() -> i64[4] { report_counts.totals }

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
    if d.end - d.body >= incoming::THRESHOLD { report_counts.large--; }
    for count, i in d.counts { report_counts.totals[i] -= count; }
    report_counts.revision++;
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
    severity: i64, row: i64, col: i64, index: i64, node: json::WireNode?,
}

fn persistent_source(sources: const u8[:], item: json::WireNode?) -> bool {
    if sources.len == 0 { return false; }
    let source, present = json::as_string(json::member(item, "source"));
    present && token_list::includes(sources, source)
}

fn source_items(items: json::WireNode?, source: const u8[:], out: ReportItem[>..]&) {
    var item .= rpc::first(items);
    while item {
        let name, present = json::as_string(json::member(item, "source"));
        if present && name == source {
            let r = lsp::read_range(json::member(item, "range"));
            out.push(ReportItem { rpc::integer(item, "severity", MISSING_LEVEL), r.start.line, r.start.character, out.len, item });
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

// Diagnostic.data is a serde_json::WireValue. Array order matters, object
// key order does not, and the final occurrence of a repeated key wins.
// Compare the two trees directly without serializing them or recursing.
struct ValuePair { left: json::WireNode?, right: json::WireNode? }

fn same_value(old: json::WireNode?, current: json::WireNode?) -> bool {
    if !rpc::nonnull(old) || !rpc::nonnull(current) { return rpc::nonnull(old) == rpc::nonnull(current); }
    var pending: ValuePair[>..<] = [];
    pending.push(ValuePair { old, current });
    while pending.len > 0 {
        let pair = pending.pop();
        let a .= pair.left;
        let b .= pair.right;
        guard a else { return false; }
        guard b else { return false; }
        var x .= a.first;
        var y .= b.first;
        if rpc::object(a) {
            if !rpc::object(b) { return false; }
            var keys = dictionary<const u8[:], i64> {};
            while x {
                let i = keys.get_or_insert(x.key, pending.len);
                if i == pending.len { pending.push(ValuePair { x, null }); }
                else { pending[i].left .= x; }
                x .= x.next;
            }
            while y {
                let i .= keys.get(y.key);
                guard i else { return false; }
                pending[i].right .= y;
                y .= y.next;
            }
        } else {
            if a.val != b.val { return false; }
            while x && y {
                pending.push(ValuePair { x, y });
                x .= x.next;
                y .= y.next;
            }
        }
    }
    true
}

fn same_note(a: json::WireNode?, b: json::WireNode?) -> bool {
    let x .= json::member(a, "location");
    let y .= json::member(b, "location");
    rpc::string(a, "message") == rpc::string(b, "message") &&
    rpc::string(x, "uri") == rpc::string(y, "uri") &&
    lsp::read_range(json::member(x, "range")) == lsp::read_range(json::member(y, "range"))
}

fn same_related(old: json::WireNode?, current: json::WireNode?) -> bool {
    if rpc::nonnull(old) != rpc::nonnull(current) { return false; }
    var a .= rpc::first(old);
    var b .= rpc::first(current);
    while a && b {
        if !same_note(a, b) { return false; }
        a .= a.next;
        b .= b.next;
    }
    a == null && b == null
}

fn same_diagnostic_fields(old: json::WireNode?, current: json::WireNode?) -> bool {
    if rpc::integer(old, "severity", MISSING_LEVEL) != rpc::integer(current, "severity", MISSING_LEVEL) ||
       lsp::read_range(json::member(old, "range")) != lsp::read_range(json::member(current, "range")) {
        return false;
    }
    let before .= json::member(old, "codeDescription");
    let after .= json::member(current, "codeDescription");
    rpc::string(before, "href") == rpc::string(after, "href")
}

fn same_diagnostic(old: json::WireNode?, current: json::WireNode?) -> bool {
    if !same_diagnostic_fields(old, current) || rpc::string(old, "message") != rpc::string(current, "message") {
        return false;
    }
    if !same_related(json::member(old, "relatedInformation"), json::member(current, "relatedInformation")) {
        return false;
    }
    for key in ["code", "tags", "data"] {
        if !same_value(json::member(old, key), json::member(current, key)) { return false; }
    }
    true
}

fn same_source(previous: json::WireNode?, current: json::WireNode?, source: const u8[:]) -> bool {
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

fn report_level(item: json::WireNode?) -> i64 {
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
                  items: json::WireNode?, persistent: const u8[:], unchanged: u8[>..]&,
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
            var nodes: json::WireNode[>..] = [];
            var decoded: u8[>..] = [];
            let previous, err = json::parse(report_body(d), nodes, decoded);
            if err.len == 0 {
                var at = 0;
                while at < persistent.len {
                    let name = token_list::next(persistent, at);
                    if same_source(previous, items, name) { token_list::add(unchanged, name); }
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
        if reports[index].end - reports[index].body >= incoming::THRESHOLD { report_counts.large--; }
        for count, i in reports[index].counts { report_counts.totals[i] -= count; }
    }
    for count, i in counts { report_counts.totals[i] += count; }
    report_counts.revision++;
    if body.len >= incoming::THRESHOLD { report_counts.large++; }
    let d = Report { server, encoding, offset, offset + file.len, offset + prefix, offset + size,
                     counts, report_counts.revision, publish_rows(table, old_rows) };
    if index < 0 { reports.push(d); } else { reports[index] = d; }
    true
}

fn update_report(file: const u8[:], server: i64, identifier: const u8[:], encoding: lsp::OffsetEncoding,
                 items: json::WireNode?, persistent: const u8[:], unchanged: u8[>..]&) -> bool {
    var bytes: u8[>..] = [];
    var table = DiagnosticTable {};
    var node .= rpc::first(items);
    if node { rpc::value(bytes, items); }
    var counts: i64[4] = [0; 4];
    var compare = false;
    while node {
        counts[report_level(node)]++;
        if add_diagnostic_row(table, node) != svc_pool::Copy.Ready { return false; }
        if !compare && persistent_source(persistent, node) {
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
        if report_file(d) != path || !marks_reports(index, d.server) { continue; }
        if starts.len == 0 { lsp::index_document(text, starts); }
        var nodes: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let items, err = json::parse(report_body(d), nodes, decoded);
        if err.len != 0 { continue; }
        let doc = lsp::Document { text, starts, d.encoding };
        lsp::diagnostics(items, doc, path, d.server, report_identifier(d), diagnostics, document.severity);
    }
}
