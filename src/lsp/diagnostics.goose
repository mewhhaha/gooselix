// Push and pull diagnostics, picker rows and the four Helix diagnostic motions.
namespace svc;

import lsp.edits;
import lsp.bulk_diagnostics;
import core.transaction;
import view.register;
import lsp.inlay_hints;

// Editor::doc_diagnostics. Every report appears in the pickers and counts,
// but a document only marks those of the servers its language names, unless
// it turns their diagnostics off.
fn marks_reports(index: i64, client: const lsp::Client&) -> bool {
    for c in connections {
        let slot = pull_slot(index, c.client.id);
        if slot >= 0 && svc_pool::bytes(c.client.name) == svc_pool::bytes(client.name) &&
           lsp::has_feature(providers(documents[index])[slot].features, "diagnostics") { return true; }
    }
    false
}

fn marks_reports(index: i64, server: i64) -> bool {
    for c in connections { if c.client.id == server { return marks_reports(index, c.client); } }
    false
}

fn receive_diagnostics(c: Connection, uri: const u8[:], version: i64, namespace_id: const u8[:],
                       items: json::WireNode?) {
    if !rpc::array(items) { return; }
    var file: u8[>..] = [];
    if !lsp::decode_uri(uri, file) { return; }
    var identifier: u8[>..] = [];
    identifier.append(namespace_id);
    let index = document_index(file);
    if index >= 0 && !documents[index].servers { return; }
    let active = file == buffer.path;
    if version != diagnostic_batch::UNVERSIONED && index >= 0 && version != documents[index].number { return; }
    let persistent = if index >= 0 { stored(documents[index].persistent) } else { "" };
    report_arrived(file);
    if publish_prepared(c, file, identifier, items) { return; }
    let maximum = if index >= 0 { documents[index].severity } else { 4 };
    var unchanged: u8[>..] = [];
    if !update_report(file, c.client.id, identifier, c.client.encoding, items, persistent, unchanged) { return; }
    event::request_redraw(redraw);
    if index < 0 || !marks_reports(index, c.client) { return; }
    let diagnostics .= edit_diagnostics();
    if active {
        lsp::diagnostics(items, current_document(c), file, c.client.id, identifier, diagnostics, maximum, unchanged);
    } else {
        let text = stored(documents[index].text);
        var starts: i64[>..] = [];
        lsp::index_document(text, starts);
        lsp::diagnostics(items, lsp::Document { text, starts, c.client.encoding },
                         file, c.client.id, identifier, diagnostics, maximum, unchanged);
    }
}

fn diagnostic_context(c: Connection, start: i64, end: i64, out: u8[>..]&) {
    diagnostic_context(buffer.path, current_document(c), start, end, out);
}

fn diagnostic_context(file: const u8[:], doc: lsp::Document, start: i64, end: i64, out: u8[>..]&) {
    let diagnostics .= diagnostic_records();
    var positions = lsp::PositionCursor {};
    var first = true;
    for d in diagnostics.entries {
        // Include overlapping diagnostics from all providers. Offsets
        // are re-encoded for the server receiving this action request.
        if diagnostic::field(diagnostics, d.path) != file ||
           (d.start != start && (d.start >= end || d.end <= start)) { continue; }
        if !first { out.push(','); }
        lsp::diagnostic_to_lsp_diagnostic(out, doc, diagnostics, d, positions);
        first = false;
    }
}

// get_truncated_path abbreviates each directory to its first scalar.
fn diagnostic_path(file: const u8[:], out: u8[>..]&) {
    let name = path::relative(file, buffer.cwd);
    var a = 0;
    for ch, i in name {
        if ch != '/' { continue; }
        if i > a { out.append(name[a..hx::next_char(name, a)]); }
        out.push('/');
        a = i + 1;
    }
    out.append(name[a..]);
}

// Every server report is already sorted. Merge the head of each run
// by severity, path components, position, server and pull identifier.
struct DiagnosticRun {
    report: i64, pos: i64, end: i64, offset: i64,
    path: i64, past: i64, short: i64, until: i64, encoding: i64,
}

fn run_before(a: DiagnosticRun, b: DiagnosticRun) -> bool {
    let x = report_rows.items[a.pos];
    let y = report_rows.items[b.pos];
    let left = diagnostic_rank(x.level);
    let right = diagnostic_rank(y.level);
    if left != right { return left < right; }
    let lr = reports[a.report];
    let rr = reports[b.report];
    let by_file = path::component_order(report_file(lr), report_file(rr));
    if by_file != 0 { return by_file < 0; }
    if row_before(x, y) { return true; }
    if row_before(y, x) { return false; }
    if lr.server != rr.server { return lr.server < rr.server; }
    compare(report_identifier(lr), report_identifier(rr)) < 0
}

fn sink_run(heap: DiagnosticRun[:], start: i64) {
    var p = start;
    let run = heap[p];
    while p * 2 + 1 < heap.len {
        var next = p * 2 + 1;
        if next + 1 < heap.len && run_before(heap[next + 1], heap[next]) { next++; }
        if !run_before(heap[next], run) { break; }
        heap[p] = heap[next];
        p = next;
    }
    heap[p] = run;
}

fn diagnostic_picker(workspace: bool) {
    begin_menu(if workspace { "Workspace diagnostics" } else { "Diagnostics" }, buffer.version);
    result.preview = true;
    var heap: DiagnosticRun[>..] = [];
    var labels: u8[>..] = [];
    var path: u8[>..] = [];
    let limit = unix::document_limit();
    for d, i in reports {
        let file = report_file(d);
        let rows = d.table.rows;
        if rows.len == 0 || (!workspace && file != buffer.path) { continue; }
        let full = menu.data.len;
        let short = labels.len;
        if workspace {
            path.clear();
            diagnostic_path(file, path);
            label_field(labels, path);
            labels.push('\t');
        }
        // Every jump in this run shares one path owned by the menu.
        menu.data.append(file);
        let encoding = if d.encoding == lsp::OffsetEncoding.Utf8 { 8 }
                       else if d.encoding == lsp::OffsetEncoding.Utf16 { 16 } else { 32 };
        heap.push(DiagnosticRun { i, rows.at, rows.at + rows.len, d.table.data.at,
                                  full, menu.data.len, short, labels.len, encoding });
    }
    for i in heap.len / 2 { sink_run(heap, heap.len / 2 - i - 1); }
    while heap.len > 0 {
        let run = heap[0];
        let row = report_rows.items[run.pos];
        let extra = row.end - row.first + run.until - run.short;
        let separator = if menu.items.len > 0 { 1 } else { 0 };
        if menu.items.len >= limit / 128 || extra + separator > limit - result.menu.len {
            status("Too many diagnostics for this picker", event::Severity.Warning);
            break;
        }
        if separator != 0 { result.menu.push('\n'); }
        let from = run.offset + row.first;
        let to = run.offset + row.end;
        if workspace {
            let at = run.offset + row.message;
            result.menu.append(report_labels.items[from..at]);
            result.menu.append(labels[run.short..run.until]);
            result.menu.append(report_labels.items[at..to]);
        } else { result.menu.append(report_labels.items[from..to]); }
        let r = row.range;
        menu.items.push(Item {
            a: run.path, b: run.past, row: r.start.line, col: r.start.character,
            last_row: r.end.line, last_col: r.end.character, index: run.encoding, show_diagnostic: true, ..
        });
        heap[0].pos++;
        if heap[0].pos == run.end {
            let last = heap.pop();
            if heap.len == 0 { break; }
            heap[0] = last;
        }
        if heap.len > 1 { sink_run(heap, 0); }
    }
    if menu.items.len == 0 { result.empty_menu = true; }
    event::request_redraw(redraw);
}

fn yank_diagnostic(name: const u8[:], start: i64, end: i64) {
    if name.len > 0 && hx::next_char(name, 0) != name.len {
        var problem: u8[>..] = [];
        format(problem, "'yank-diagnostic': Invalid register ", name);
        status(problem, event::Severity.Error);
        return;
    }
    let diagnostics .= diagnostic_records();
    let primary = hx::range(start, end);
    for d in diagnostics.entries {
        if diagnostic::field(diagnostics, d.path) != buffer.path ||
           !hx::overlaps(primary, hx::range(d.start, d.end)) { continue; }
        reg::add(diagnostic_yank, diagnostic::field(diagnostics, d.message));
    }
    if diagnostic_yank.items.len == 0 {
        status("'yank-diagnostic': No diagnostics under primary selection", event::Severity.Error);
        return;
    }
    result.yank_register = if name.len > 0 { hx::char_at(name, 0) } else { '+' };
    event::request_redraw(redraw);
}

fn diagnostic_motion(name: const u8[:], cursor: i64) -> bool {
    let diagnostics .= diagnostic_records();
    if name == "diagnostics_picker" || name == "workspace_diagnostics_picker" {
        // A scratch buffer has no URI to look up.
        let workspace = name == "workspace_diagnostics_picker";
        if workspace || buffer.path.len > 0 { diagnostic_picker(workspace); }
        return true;
    }
    let first = name == "goto_first_diag";
    let last = name == "goto_last_diag";
    if !first && !last && name != "goto_next_diag" && name != "goto_prev_diag" { return false; }
    let forward = first || name == "goto_next_diag";
    var position = if first { -1 } else if last { buffer.length + 1 } else { cursor };
    var index = -1;
    for _ in (if first || last { 1 } else { min(buffer.count, diagnostics.entries.len) }) {
        let hit = diagnostic::nearest(diagnostics, buffer.path, position, forward);
        if hit < 0 { break; }
        index = hit;
        position = diagnostics.entries[hit].start;
    }
    if index >= 0 {
        let entry = diagnostics.entries[index];
        result.push_jump = true;
        select(hx::with_direction(hx::range(entry.start, entry.end), name != "goto_prev_diag"));
        result.show_diagnostic = true;
    }
    true
}

// Keep diagnostic boundaries attached to words between server updates.
// Input offsets are old document bytes and must be mapped before sync.
fn map_document_diagnostics(file: const u8[:], old: const u8[:], text: const u8[:],
                            edits: const diff::Change[:] = []) {
    if !annotated(file) || !map_diagnostic_bytes(file, old, text, edits) { return; }
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    place_diagnostics(file, lsp::Document { text, starts, lsp::OffsetEncoding.Utf8 }, [], 0);
}

// Find the new lines of mapped diagnostics. An edit of the current document
// only patches its row index, so this can wait for the synced snapshot.
// Lines before all edits stay the same, and those after them move together.
fn place_diagnostics(file: const u8[:], doc: lsp::Document, edits: const diff::Change[:], old_rows: i64) {
    let diagnostics .= diagnostic_records();
    let first = if edits.len > 0 { edits[0].a } else { 0 };
    let past = if edits.len > 0 { edits[edits.len - 1].b } else { doc.text.len };
    let moved = lsp::indexed_lines(doc.starts) - old_rows;
    for &entry in diagnostics.entries {
        if diagnostic::field(diagnostics, entry.path) != file { continue; }
        entry.line = moved_line(doc, entry.line, entry.start, first, past, moved);
        entry.last_line = moved_line(doc, entry.last_line, entry.end, first, past, moved);
    }
    diagnostic::order(diagnostics);
}

fn moved_line(doc: lsp::Document, line: i64, at: i64, first: i64, past: i64, moved: i64) -> i64 {
    if at < first { line } else if at > past { line + moved } else { lsp::pos_to_lsp_pos(doc, at).line }
}

struct Annotated { links: bool, colors: bool, inlays: bool, highlights: bool, diagnostics: bool }

fn annotations_of(file: const u8[:]) -> Annotated {
    let index = if links.len > 0 || colors.len > 0 || hints.items.len > 0 || highlight_windows.len > 0 {
        document_index(file)
    } else { -1 };
    Annotated { links:index >= 0 && ordered_links(index).len > 0, colors:has_colors(index), inlays:has_inlays(index),
                highlights:has_highlights(index), diagnostics:diagnostic_records().entries.len > 0 }
}

fn annotated(file: const u8[:]) -> bool {
    let has = annotations_of(file);
    has.links || has.colors || has.inlays || has.highlights || has.diagnostics
}

fn move_annotations(file: const u8[:], old: const u8[:], t: const hx::Transaction&, length: i64) -> bool {
    let diagnostics .= diagnostic_records();
    let index = document_index(file);
    let has = annotations_of(file);
    if has.links { map_links(index, old, t); }
    if has.colors { map_colors(index, old, t); }
    if has.inlays { map_inlays(index, old, t); }
    if has.highlights { map_highlights(index, old, t, length); }
    if !has.diagnostics { return false; }
    mapped_revision++;
    var count = 0;
    var mapping = hx::Mapping {};
    for entry in diagnostics.entries {
        var next = entry;
        if diagnostic::field(diagnostics, entry.path) == file {
            next.start = hx::map_endpoint(old, t, mapping, entry.start,
                if entry.starts_at_word { hx::Assoc.BeforeWord } else { hx::Assoc.After });
            if entry.zero_width { next.end = next.start; }
            else {
                var right = mapping;
                next.end = hx::map_endpoint(old, t, right, entry.end,
                    if entry.ends_at_word { hx::Assoc.AfterWord } else { hx::Assoc.Before });
                if next.start >= next.end { continue; }
            }
        }
        diagnostics.entries[count] = next;
        count++;
    }
    diagnostics.entries.pop_n(diagnostics.entries.len - count);
    true
}

fn map_steps(file: const u8[:]) -> bool {
    var mapped = false;
    for step in edit_steps {
        var t = hx::Transaction {};
        for e in step_edits[step.first..step.past] { hx::change(t, e.start, e.end, step_data[e.a..e.b]); }
        mapped = move_annotations(file, "", t, step.length);
    }
    mapped
}

fn map_diagnostic_bytes(file: const u8[:], old: const u8[:], text: const u8[:],
                        edits: const diff::Change[:]) -> bool {
    var changes: diff::Change[>..] = [];
    if edits.len == 0 { diff::compare_ropes(old, text, changes); }
    var t = hx::Transaction {};
    for h in (if edits.len > 0 { edits } else { changes[..] }) {
        hx::change(t, h.start, h.end, text[h.a..h.b]);
    }
    move_annotations(file, old, t, text.len)
}
