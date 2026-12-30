// Push and pull diagnostics, picker rows and the four Helix diagnostic motions.
namespace svc;

import lsp.edits;
import core.transaction;
import lsp_types.inlay_hint;
import lsp_types.color;
var colors: lsp::DocumentColor[>..] = [];

var hints = lsp::Inlays {};

fn receive_diagnostics(c: Connection, uri: const u8[:], version: i64, identifier: const u8[:],
                       items: json::Node?) {
    if !rpc::array(items) { return; }
    var file: u8[>..] = [];
    if !lsp::decode_uri(uri, file) { return; }
    if file == buffer.path {
        if version >= 0 && version != buffer.version { return; }
        lsp::diagnostics(items, current_document(c), file, c.client.id, identifier, diagnostics);
    } else {
        let index = document_index(file);
        if index >= 0 && version >= 0 && version != documents[index].version { return; }
        var text: u8[>..] = [];
        if rpc::first(items) != null && !read_target(file, text) { return; }
        var starts: i64[>..] = [];
        lsp::index_document(text, starts);
        lsp::diagnostics(items, lsp::Document { text, starts, c.client.encoding },
                         file, c.client.id, identifier, diagnostics);
    }
    event::request_redraw(redraw);
}

fn diagnostic_context(c: Connection, start: i64, end: i64, out: u8[>..]&) {
    var first = true;
    for d in diagnostics.entries {
        // Include overlapping diagnostics from all providers. Offsets
        // are re-encoded for the server receiving this action request.
        if diagnostic::field(diagnostics, d.path) != buffer.path ||
           (d.start != start && (d.start >= end || d.end <= start)) { continue; }
        if !first { out.push(','); }
        lsp::diagnostic_to_lsp_diagnostic(out, current_document(c), diagnostics, d);
        first = false;
    }
}

fn diagnostic_row(d: diagnostic::Diagnostic, file: const u8[:], workspace: bool) {
    let source = diagnostic::field(diagnostics, d.source);
    let message = diagnostic::field(diagnostics, d.message);
    let severity = if !d.level_present { "" } else if d.level == 1 { "ERROR" }
        else if d.level == 2 { "WARN" } else if d.level == 3 { "INFO" } else { "HINT" };
    let raw = diagnostic::field(diagnostics, d.code);
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    var code: u8[>..] = [];
    if raw.len > 0 && raw[0] == '"' {
        let value, _ = json::parse(raw, nodes, decoded);
        code.append(rpc::text(value));
    } else { code.append(raw); }
    let item = Item { start: d.end, end: d.start, row: d.line, last_row: d.last_line, .. };
    if workspace {
        add_row([severity, source, code[..], path::relative(file, buffer.cwd), message], item, file);
    } else { add_row([severity, source, code[..], message], item, file); }
}

fn diagnostic_picker(workspace: bool) {
    begin_menu(if workspace { "Workspace diagnostics" } else { "Diagnostics" }, buffer.version);
    result.preview = true;
    // The Rust menu uses a stable severity sort. Keep same-level entries
    // in the document order used by diagnostic motions.
    for level in 1..5 {
        for d in diagnostics.entries {
            if (if d.level_present { d.level } else { 4 }) != level { continue; }
            let file = diagnostic::field(diagnostics, d.path);
            if workspace || file == buffer.path { diagnostic_row(d, file, workspace); }
        }
    }
    if menu.items.len == 0 { result.empty_menu = true; }
}

fn yank_diagnostic(reg: const u8[:], start: i64, end: i64) {
    if reg.len > 0 && hx::next_char(reg, 0) != reg.len { status("Invalid register"); return; }
    let primary = hx::range(start, end);
    var count = 0;
    for d in diagnostics.entries {
        if diagnostic::field(diagnostics, d.path) != buffer.path ||
           !hx::overlaps(primary, hx::range(d.start, d.end)) { continue; }
        if count > 0 { result.yank.push('\n'); }
        result.yank.append(diagnostic::field(diagnostics, d.message));
        count++;
    }
    if count == 0 { status("No diagnostics under primary selection"); return; }
    var message: u8[>..] = [];
    format(message, "Yanked ", count, if count == 1 { " diagnostic" } else { " diagnostics" },
           " to register ", if reg.len > 0 { reg } else { "+" });
    status(message);
}

fn diagnostic_motion(name: const u8[:], cursor: i64) -> bool {
    if name == "diagnostics_picker" || name == "workspace_diagnostics_picker" {
        diagnostic_picker(name == "workspace_diagnostics_picker");
        return true;
    }
    let first = name == "goto_first_diag";
    let last = name == "goto_last_diag";
    if !first && !last && name != "goto_next_diag" && name != "goto_prev_diag" { return false; }
    let forward = first || name == "goto_next_diag";
    var position = if first { -1 } else if last { buffer.text.len + 1 } else { cursor };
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
        status(diagnostic::field(diagnostics, entry.message));
    }
    true
}

// Keep diagnostic boundaries attached to words between server updates.
// Input offsets are old document bytes and must be mapped before sync.
fn map_diagnostics(text: const u8[:]) {
    map_document_diagnostics(buffer.path, buffer.text, text);
}

fn map_document_diagnostics(file: const u8[:], old: const u8[:], text: const u8[:]) {
    if diagnostics.entries.len == 0 { return; }
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(old, text, changes);
    var t = hx::Transaction {};
    for h in changes { hx::change(t, h.start, h.end, text[h.a..h.b]); }
    var starts: i64[>..] = [];
    lsp::index_document(text, starts);
    let doc = lsp::Document { text, starts, lsp::OffsetEncoding.Utf8 };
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
            next.line = lsp::pos_to_lsp_pos(doc, next.start).line;
            next.last_line = lsp::pos_to_lsp_pos(doc, next.end).line;
        }
        diagnostics.entries[count] = next;
        count++;
    }
    diagnostics.entries.pop_n(diagnostics.entries.len - count);
    sort(diagnostics.entries) { a, b =>
        a.start < b.start || (a.start == b.start &&
          (a.end < b.end || (a.end == b.end && a.level < b.level)))
    };
}
