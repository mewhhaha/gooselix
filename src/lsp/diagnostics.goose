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
        if d.server != c.client.id || d.start > end || d.end < start ||
           diagnostic::field(diagnostics, d.path) != buffer.path { continue; }
        if !first { out.push(','); }
        lsp::diagnostic_to_lsp_diagnostic(out, current_document(c), diagnostics, d);
        first = false;
    }
}

fn diagnostic_picker(workspace: bool) {
    begin_menu(if workspace { "Workspace diagnostics" } else { "Diagnostics" }, buffer.version);
    for d in diagnostics.entries {
        let file = diagnostic::field(diagnostics, d.path);
        let local = file == buffer.path;
        if !workspace && !local { continue; }
        var label: u8[>..] = [];
        if workspace { format(label, path::relative(file, buffer.cwd), ":"); }
        format(label, d.line + 1, "  ", diagnostic::label(d.level), "  ",
               diagnostic::field(diagnostics, d.message));
        if local { add_item(label, Item { start: d.start, end: d.end, .. }); }
        else { add_item(label, Item { row: d.line, .. }, file); }
    }
    if menu.items.len == 0 { status("No diagnostics"); }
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

fn remove_diagnostics(server: i64) {
    lsp::clear_colors(colors, server);
    var count = 0;
    for entry in diagnostics.entries {
        if entry.server == server { continue; }
        diagnostics.entries[count] = entry;
        count++;
    }
    diagnostics.entries.pop_n(diagnostics.entries.len - count);
    if count == 0 { diagnostics.data.clear(); }
}
