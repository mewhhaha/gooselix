// helix-view/src/handlers/lsp.rs. Build a report in bounded steps while
// the complete wire message stays pending. A generation belongs to exactly
// one frame. It can never become current again after a blocking operation,
// disconnect, or canceled pull consumes that frame.
namespace svc;

import lsp.connections;
import lsp.incoming;

struct DiagnosticWork {
    ticket: i64 = 0, index: i64 = -1, active: bool = false,
    revision: i64 = -1, maximum: i64 = 4,
    path: diagnostic::Field = diagnostic::Field {},
    identifier: diagnostic::Field = diagnostic::Field {},
    next: i64 = 0, ready: bool = false, compare: bool = false,
    failed: bool = false, counts: i64[4] = [0; 4],
}

var work = DiagnosticWork {};
var staged_cursor = lsp::DiagnosticCursor {};
var staged_starts: i64[>..] = [];

fn prepare_diagnostics(c: Connection, deadline_ns: i64) -> bool {
    let staged_diagnostics .= pending_diagnostics();
    let report = incoming::reader.report;
    if report < 0 || incoming::nodes[report].first == null { return true; }
    let root .= incoming::node(0);
    let kind = rpc::classify(root);
    var file: u8[>..] = [];
    var identifier: u8[>..] = [];
    var version = -1;
    if kind == rpc::Kind.Notification && rpc::string(root, "method") == lsp_notification::PublishDiagnostics {
        let params = incoming::member(0, "params");
        if !lsp::has_feature(c.client, "diagnostics") || incoming::member(params, "diagnostics") != report ||
           !lsp::decode_uri(rpc::string(incoming::node(params), "uri"), file) { return true; }
        version = rpc::integer(incoming::node(params), "version", -1);
    } else if kind == rpc::Kind.Success {
        let result_index = incoming::member(0, "result");
        if incoming::member(result_index, "items") != report ||
           rpc::string(incoming::node(result_index), "kind") != "full" { return true; }
        let id = rpc::integer(root, "id");
        for request in rpc::pending(c.wire) {
            if request.id != id || request.method != lsp_request::DocumentDiagnosticRequest { continue; }
            let target = request.context - 1;
            let slot = pull_slot(target, c.client.id);
            if slot < 0 || providers(documents[target])[slot].pull.pending != id { return true; }
            file.append(stored(documents[target].file));
            identifier.append(svc_pool::bytes(c.client.identifier));
            version = request.version;
            break;
        }
        if file.len == 0 { return true; }
    } else { return true; }

    let index = document_index(file);
    if index >= 0 && !documents[index].servers { return true; }
    let active = file == buffer.path;
    let revision = if active { buffer.version } else if index >= 0 { documents[index].version } else { -1 };
    // Versioned reports are discarded by the normal dispatch guards.
    // Unversioned reports restart on the latest snapshot after an edit.
    if version >= 0 && revision >= 0 && version != revision { return true; }
    let persistent = if index >= 0 { stored(documents[index].persistent) } else { "" };
    let maximum = if index >= 0 { documents[index].severity } else { 4 };
    if work.ticket != c.wire.decode_ticket || revision != work.revision || active != work.active ||
       work.index != index || work.maximum != maximum {
        diagnostic::clear(staged_diagnostics);
        staged_starts.clear();
        staged_cursor.marks.clear();
        staged_cursor.line = -1;
        if !active && index >= 0 { lsp::index_document(stored(documents[index].text), staged_starts); }
        let batch = lsp::diagnostic_batch(staged_diagnostics, file, identifier, c.client.id, maximum);
        work = DiagnosticWork {
            ticket: c.wire.decode_ticket, index: index, active: active,
            revision: revision, maximum: maximum, path: batch.path, identifier: batch.identifier,
            next: report + 1, ..
        };
    }
    let batch = lsp::DiagnosticBatch { work.path, work.identifier, c.client.id, maximum };
    let doc = if active { current_document(c) }
              else { lsp::Document { if index >= 0 { stored(documents[index].text) } else { "" },
                                     staged_starts, c.client.encoding } };
    var check = 0;
    while work.next >= 0 {
        let item .= incoming::node(work.next);
        work.counts[report_level(item)]++;
        if !work.compare && persistent.len > 0 && diagnostic::includes(persistent, rpc::string(item, "source")) {
            work.compare = true;
        }
        if (active || index >= 0) && !lsp::append_diagnostic(item, doc, batch, staged_cursor, staged_diagnostics) {
            work.failed = true;
            break;
        }
        work.next = incoming::following(work.next);
        check++;
        if check == 64 {
            if work.next >= 0 && clock_ns() >= deadline_ns { return false; }
            check = 0;
        }
    }
    work.ready = true;
    true
}

fn publish_prepared(c: Connection, file: const u8[:], identifier: const u8[:], items: json::Node?,
                    persistent: const u8[:]) -> bool {
    let diagnostics .= diagnostic_records();
    let staged_diagnostics .= pending_diagnostics();
    if !work.ready || work.ticket != c.wire.decode_ticket { return false; }
    work.ready = false;
    if work.failed { return true; }
    let at = c.wire.consumed - incoming::reader.length;
    let body = rpc::input(c.wire)[at + incoming::reader.report_start..at + incoming::reader.report_end];
    var unchanged: u8[>..] = [];
    if !install_report(file, c.client.id, identifier, c.client.encoding, items,
                       if work.compare { persistent } else { "" }, unchanged, body, work.counts) { return true; }
    if work.active || work.index >= 0 {
        var replace_all = unchanged.len == 0;
        if replace_all {
            for entry in diagnostics.entries {
                if entry.server != c.client.id || diagnostic::field(diagnostics, entry.path) != file ||
                   diagnostic::field(diagnostics, entry.identifier) != identifier { replace_all = false; break; }
            }
        }
        if replace_all {
            // Complete single-provider reports are already in the desired
            // arena. Exchanging owners avoids another multi-megabyte copy.
            diagnostic::order(staged_diagnostics);
            using_primary = !using_primary;
        } else {
            diagnostic::replace_provider(diagnostics, file, c.client.id, identifier, staged_diagnostics, unchanged);
        }
    }
    event::request_redraw(redraw);
    true
}
