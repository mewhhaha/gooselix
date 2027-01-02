// helix-view/src/handlers/lsp.rs. Build a report in bounded steps while
// the complete wire message stays pending. A generation belongs to exactly
// one frame. It can never become current again after a blocking operation,
// disconnect, or canceled pull consumes that frame.
namespace svc;

import lsp.position_cache;
import lsp.connections;
import lsp.incoming;
import stdx.order;
import lsp.persistent;

struct MetadataScan {
    started: bool = false, tag: i64 = -1, note: i64 = -1,
    unnecessary: bool = false, deprecated: bool = false,
}

struct DiagnosticWork {
    metadata: MetadataScan = MetadataScan {},
    ticket: i64 = 0, index: i64 = -1, active: bool = false,
    revision: i64 = -1, maximum: i64 = 4,
    path: diagnostic::Field = diagnostic::Field {},
    identifier: diagnostic::Field = diagnostic::Field {},
    next: i64 = 0, ordinal: i64 = 0, partial: i64 = -1, ready: bool = false, compare: bool = false,
    failed: bool = false, only_persistent: bool = true, counts: i64[4] = [0; 4],
    previous: i64 = 0, checked: i64 = 0, duplicate: bool = false,
    mapped: i64 = -1, publication: diagnostic::Publication = diagnostic::Publication.Pending,
}

root struct StagedDiagnostics {
    work: DiagnosticWork = DiagnosticWork {},
    starts: i64[>..] = [],
    // A single diagnostic can carry more tags and related locations than
    // an ordinary report has rows. Retain the next node in each list across
    // turns. Keep only the recognized tags needed for code actions.
    tags: u8[>..] = [],
}
var staging = StagedDiagnostics {};
var staged_merge = diagnostic::Merge {};
var staged_order = ordering::Order {};
var staged_cursor = lsp::PositionCursor {};


fn prepare_metadata(check: bool, deadline_ns: i64) -> bool {
    let scan .= staging.work.metadata;
    if !scan.started {
        if check && !diagnostic_batch::valid_fields(incoming::node(staging.work.next)) {
            staging.work.failed = true;
            return true;
        }
        scan.started = true;
        staging.tags.clear();
        scan.tag = incoming::first(incoming::member(staging.work.next, "tags"));
        if check { scan.note = incoming::first(incoming::member(staging.work.next, "relatedInformation")); }
    }
    var steps = 0;
    while scan.tag >= 0 {
        let tag .= incoming::node(scan.tag);
        if check && !diagnostic_batch::signed(tag) { staging.work.failed = true; return true; }
        let kind = rpc::number(tag);
        if kind == 1 || kind == 2 {
            staging.tags.push(kind as u8);
            if kind == 1 { scan.unnecessary = true; } else { scan.deprecated = true; }
        }
        scan.tag = incoming::following(scan.tag);
        steps++;
        if (steps & 255) == 0 && clock_ns() >= deadline_ns { return false; }
    }
    while scan.note >= 0 {
        if !diagnostic_batch::valid_note(incoming::node(scan.note)) { staging.work.failed = true; return true; }
        scan.note = incoming::following(scan.note);
        steps++;
        if (steps & 63) == 0 && clock_ns() >= deadline_ns { return false; }
    }
    true
}

fn prepare_diagnostics(c: Connection, payload: const u8[:], deadline_ns: i64) -> bool {
    let staged_diagnostics .= pending_diagnostics();
    let report = incoming::packet.state.report;
    if report < 0 { return true; }
    let root .= incoming::node(0);
    let kind = rpc::classify(root);
    var file: u8[>..] = [];
    var identifier: u8[>..] = [];
    var version = diagnostic_batch::UNVERSIONED;
    if kind == rpc::Kind.Notification && rpc::string(root, "method") == lsp::wire_name(lsp::Notification.PublishDiagnostics) {
        let params = incoming::member(0, "params");
        if incoming::member(params, "diagnostics") != report ||
           !lsp::decode_uri(rpc::string(incoming::node(params), "uri"), file) { return true; }
        let stated, _ = diagnostic_batch::version(incoming::node(params));
        version = stated;
    } else if kind == rpc::Kind.Success {
        let result_index = incoming::member(0, "result");
        if incoming::member(result_index, "items") != report ||
           rpc::string(incoming::node(result_index), "kind") != "full" { return true; }
        let id = rpc::integer(root, "id");
        for request in rpc::pending(c.wire) {
            if request.id != id || request.method != lsp::Method.DocumentDiagnostic { continue; }
            let target = request.subject;
            let slot = pull_slot(target, c.client.id);
            if slot < 0 || providers(documents[target])[slot].pull.pending != id { return true; }
            file.append(stored(documents[target].file));
            identifier.append(svc_pool::bytes(c.client.identifier));
            if request.version != documents[target].version { return true; }
            break;
        }
        if file.len == 0 { return true; }
    } else { return true; }

    let index = document_index(file);
    if index >= 0 && !documents[index].servers { return true; }
    // The document's marks are prepared with the report unless it shows none.
    let marks = index >= 0 && marks_reports(index, c.client);
    let active = file == buffer.path;
    let revision = if active { buffer.version } else if index >= 0 { documents[index].version } else { -1 };
    // Versioned reports are discarded by the normal dispatch guards.
    // Unversioned reports restart on the latest snapshot after an edit.
    if version != diagnostic_batch::UNVERSIONED && index >= 0 && version != documents[index].number { return true; }
    let persistent = if index >= 0 { stored(documents[index].persistent) } else { "" };
    let maximum = if index >= 0 { documents[index].severity } else { 4 };
    if staging.work.ticket != c.wire.decode_ticket || revision != staging.work.revision || active != staging.work.active ||
       staging.work.index != index || staging.work.maximum != maximum {
        diagnostic::clear(staged_diagnostics);
        comparing.state.ticket = 0;
        ordering::reset(staged_order);
        reset_staged_table(c.wire.decode_ticket);
        staging.starts.clear();
        lsp::reset_positions(staged_cursor);
        if !active && index >= 0 { lsp::index_document(stored(documents[index].text), staging.starts); }
        let batch = lsp::diagnostic_batch(staged_diagnostics, file, identifier, c.client.id, maximum);
        staging.work = DiagnosticWork {
            ticket: c.wire.decode_ticket, index: index, active: active,
            revision: revision, maximum: maximum, path: batch.path, identifier: batch.identifier,
            next: incoming::first(report), ..
        };
    }
    let batch = lsp::DiagnosticBatch { staging.work.path, staging.work.identifier, c.client.id, maximum };
    let doc = if active { current_document(c) }
              else { lsp::Document { if index >= 0 { stored(documents[index].text) } else { "" },
                                     staging.starts, c.client.encoding } };
    var check = 0;
    var bytes = staged_table.data.len + staged_diagnostics.data.len;
    while staging.work.next >= 0 {
        let item .= incoming::node(staging.work.next);
        if staging.work.partial < 0 {
            if !prepare_metadata(kind == rpc::Kind.Notification, deadline_ns) { return false; }
            if staging.work.failed { break; }
            let row = add_diagnostic_row(staged_table, item, deadline_ns);
            if row == svc_pool::Copy.Pending { return false; }
            if row == svc_pool::Copy.NoSpace { staging.work.failed = true; break; }
            staging.work.counts[report_level(item)]++;
            if persistent_source(persistent, item) {
                staging.work.compare = true;
            } else { staging.work.only_persistent = false; }
        }
        if marks {
            let fields = incoming::packet.fields[staging.work.ordinal];
            let tags = lsp::PreparedTags { true, staging.tags, staging.work.metadata.unnecessary, staging.work.metadata.deprecated };
            let copied = lsp::append_diagnostic(item, doc, batch, staged_cursor, staged_diagnostics,
                                                staging.work.partial, deadline_ns, "",
                                                payload[fields.code..fields.code_end], payload[fields.data..fields.data_end], tags);
            if copied == diagnostic::Stored.Pending { return false; }
            if copied == diagnostic::Stored.Overflow { staging.work.failed = true; break; }
        }
        staging.work.metadata = MetadataScan {};
        staging.work.next = incoming::following(staging.work.next);
        staging.work.ordinal++;
        check++;
        if check == 64 || staged_table.data.len + staged_diagnostics.data.len - bytes >= incoming::QUANTUM {
            if staging.work.next >= 0 && clock_ns() >= deadline_ns { return false; }
            check = 0;
            bytes = staged_table.data.len + staged_diagnostics.data.len;
        }
    }
    var compared = false;
    let previous = report_for(file, c.client.id, identifier);
    if previous >= 0 && !staging.work.failed && reports[previous].encoding == c.client.encoding {
        let d = reports[previous];
        let before = report_body(d);
        let body = payload[incoming::packet.state.report_start..incoming::packet.state.report_end];
        if staging.work.previous != d.generation {
            staging.work.previous = d.generation;
            staging.work.checked = if before.len == body.len { 0 } else { -1 };
        }
        // Equality of two large raw arrays can itself exceed one turn.
        while staging.work.checked >= 0 && staging.work.checked < body.len {
            let a = staging.work.checked;
            let b = min(a + incoming::QUANTUM, body.len);
            if before[a..b] != body[a..b] { staging.work.checked = -1; break; }
            staging.work.checked = b;
            if clock_ns() >= deadline_ns { return false; }
        }
        staging.work.duplicate = staging.work.checked == body.len;
        if !staging.work.duplicate && staging.work.compare {
            if !compare_reports(d, body, persistent, deadline_ns) { return false; }
            compared = true;
        }
    } else { staging.work.duplicate = false; }
    if !staging.work.failed && !staging.work.duplicate && incoming::packet.report_offsets.len > 0 {
        if !stage_report_rows(deadline_ns) { return false; }
        let body = payload[incoming::packet.state.report_start..incoming::packet.state.report_end];
        if !stage_report_body(file, identifier, body, deadline_ns) { return false; }
    }
    let keep_all = (staging.work.duplicate && staging.work.only_persistent) || (compared && !comparing.state.remap);
    if !staging.work.failed && marks && !keep_all {
        if !diagnostic::order_until(staged_diagnostics, staged_order, deadline_ns) { return false; }
        // Edits, closes and other providers can change the retained records
        // while this frame is being prepared. Restart only the affected merge.
        if staging.work.mapped != arenas.mapped {
            diagnostic::reset(staged_merge, combined_diagnostics());
            staging.work.mapped = arenas.mapped;
        }
        let unchanged = if staging.work.duplicate { persistent } else if compared { comparing.kept[..] } else { "" };
        staging.work.publication = diagnostic::combine(diagnostic_records(), file, c.client.id, identifier,
                                               staged_diagnostics, unchanged, staged_merge,
                                               combined_diagnostics(), deadline_ns);
        if staging.work.publication == diagnostic::Publication.Pending { return false; }
        if staging.work.publication == diagnostic::Publication.Overflow { staging.work.failed = true; }
    }
    staging.work.ready = true;
    true
}

fn publish_prepared(c: Connection, file: const u8[:], identifier: const u8[:], items: json::WireNode?) -> bool {
    if !staging.work.ready || staging.work.ticket != c.wire.decode_ticket { return false; }
    staging.work.ready = false;
    if staging.work.failed { return true; }
    let at = c.wire.consumed - incoming::packet.state.length;
    let body = if rpc::first(items) == null { "" }
               else { rpc::input(c.wire)[at + incoming::packet.state.report_start..at + incoming::packet.state.report_end] };
    var unchanged: u8[>..] = [];
    if !staging.work.duplicate && !install_report(file, c.client.id, identifier, c.client.encoding, items,
                                           "", unchanged, body, staging.work.counts, staged_table, true) { return true; }
    let old = arenas.current;
    if staging.work.publication == diagnostic::Publication.Fresh {
        arenas.current = arenas.staged;
        arenas.staged = old;
        arenas.mapped++;
    } else if staging.work.publication == diagnostic::Publication.Combined {
        arenas.current = arenas.merged;
        arenas.merged = old;
        arenas.mapped++;
    }
    event::request_redraw(redraw);
    true
}
