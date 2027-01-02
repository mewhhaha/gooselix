namespace svc;

import lsp.services;
import lsp.language_options;
import core.syntax;
import tui.buffer;

// InlayHintKind of the protocol.
fn hint_kind(kind: i64) -> tui::InlayKind {
    match kind { 1 => tui::InlayKind.Type, 2 => tui::InlayKind.Parameter, _ => tui::InlayKind.Other, }
}

// With inline diagnostics on every line, off-screen messages determine
// vertical motion. Otherwise only the visible rows (including crossing
// spans) and the destination of cursor-follow need complete labels.
fn large_diagnostics() -> bool {
    let diagnostics .= live_diagnostics();
    diagnostics.entries.len > 512 || diagnostics.data.len > 65536
}

fn decorate_diagnostics(frame: tui::Frame&, file: const u8[:], top: i64 = 0, height: i64 = 24,
                        cursor_line: i64 = -1) {
    let clipped = cursor_line >= 0;
    let diagnostics .= live_diagnostics();
    let run .= diagnostic::run_of(diagnostics, file);
    guard run else {
        if clipped { tui::diagnostic_counts(frame, [0; 4]); }
        return;
    }
    if clipped { tui::diagnostic_counts(frame, run.counts); }
    let index = document_index(file);
    var provider: i64 = -1;
    var served = true;
    let some = clipped && run.rising;
    let above = min(top, cursor_line) - height - run.tallest;
    let below = max(top + 2 * height, cursor_line + height);
    let first = if some { diagnostic::first_entry(diagnostics, run) { _, line => line >= above } } else { run.first };
    for i in first..run.past {
        let entry = diagnostic::located(diagnostics, run, i);
        if some && entry.line > below { break; }
        let last = max(entry.line, entry.last_line);
        if clipped && (last < top - height || entry.line > top + 2 * height) &&
           (last < cursor_line - height || entry.line > cursor_line + height) { continue; }
        if entry.server != provider {
            provider = entry.server;
            served = index < 0 || serves_diagnostics(index, provider);
        }
        tui::diagnostic(frame, entry.line, entry.start, entry.end, entry.level,
                        diagnostic::field(diagnostics, entry.message), entry.unnecessary,
                        entry.deprecated, entry.level_present, diagnostic::field(diagnostics, entry.code), served);
    }
}

// ui/picker/handlers.rs, PreviewRequest: a file that no buffer holds takes its
// marks from the servers that its language names. The positions belong to the
// previewed text, so they are converted once for each text and each report.
struct PreviewMarks { language: i64 = -1, size: i64 = -1, revision: i64 = -1 }
var preview_file: u8[>..] = [];
var preview_marks = PreviewMarks {};
var preview_records = diagnostic::Diagnostics {};

fn preview_diagnostics(file: const u8[:], text: const u8[:], language: i64, cwd: const u8[:], local: bool) {
    let asked = PreviewMarks { language, text.len, report_counts.revision };
    if preview_file == file && preview_marks == asked { return; }
    preview_file.clear();
    preview_file.append(file);
    preview_marks = asked;
    diagnostic::clear(preview_records);
    if language < 0 { return; }
    var user = toml::Tree {};
    lsp::language_config(cwd, "", local, user);
    let name = syntax::language_name(language);
    var names: u8[>..] = [];
    lsp::server_names(user, name, names);
    var persistent: u8[>..] = [];
    let severity = diagnostic_options(user, name, persistent);
    var starts: i64[>..] = [];
    for d in reports {
        if report_file(d) != file { continue; }
        var plan = lsp::ServerConfig {};
        for c in connections { if c.client.id == d.server { plan.name.append(svc_pool::bytes(c.client.name)); } }
        if plan.name.len == 0 || !token_list::includes(names, plan.name) { continue; }
        lsp::language_features(user, name, plan);
        if !lsp::has_feature(lsp::plan_features(plan), lsp::Feature.Diagnostics) { continue; }
        if starts.len == 0 { lsp::index_document(text, starts); }
        var nodes: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let items, err = json::parse(report_body(d), nodes, decoded);
        if err.len != 0 { continue; }
        lsp::diagnostics(items, lsp::Document { text, starts, d.encoding }, file, d.server,
                         report_identifier(d), preview_records, severity);
    }
}

fn decorate_preview(frame: tui::Frame&, file: const u8[:], text: const u8[:], cwd: const u8[:], local: bool) {
    if reports.len == 0 { return; }
    preview_diagnostics(file, text, syntax::detect(file, text), cwd, local);
    for d in preview_records.entries {
        tui::diagnostic(frame, d.line, d.start, d.end, d.level, diagnostic::field(preview_records, d.message),
                        d.unnecessary, d.deprecated, d.level_present, diagnostic::field(preview_records, d.code), true);
    }
}

fn decorate(frame: tui::Frame&, file: const u8[:], view: i64 = 0, top: i64 = 0, height: i64 = 24,
            cursor_line: i64 = -1) {
    decorate_diagnostics(frame, file, top, height, cursor_line);
    let current = dap::current_line(file);
    let source = dap::find_source(file);
    var has_breakpoint = false;
    for point in dap::points.entries {
        if point.source != source || point.line > 0x7FFFFFFFFFFFFFFF { continue; }
        let line = point.line as i64;
        tui::breakpoint(frame, line, point.verified, line == current,
                        point.condition.end > point.condition.start, point.log.end > point.log.start);
        if line == current { has_breakpoint = true; }
    }
    if current >= 0 && !has_breakpoint { tui::breakpoint(frame, current, true, true, false, false, true); }
    for h in git_hunks(file) {
        tui::hunk(frame, h.after_start, h.after_end, vcs::kind(h));
    }
    let index = document_index(file);
    if index >= 0 && colors.len > 0 {
        for i in first_color(index)..colors.len {
            let color = colors[i];
            if color.document != index { break; }
            tui::document_color(frame, color.start, color.end, color.r, color.g, color.b, color.a);
        }
    }
    if index >= 0 && link_cache.rows.len > 0 {
        var ranges: hx::Range[>..] = [];
        document_link_ranges(index, ranges);
        for r in ranges { tui::highlight(frame, r.anchor, r.head, "markup.link.url"); }
    }
    if preferences.inlay_hints && index >= 0 {
        track_view(view, index, top, height);
        // Keep padding outside the three label layers, even where several
        // hints attach to exactly the same grapheme.
        for layer in [-1, 1, 2, 0, -2] {
            for h in hints.items {
                if h.view != view { continue; }
                if layer == h.kind {
                    let a = if h.left { h.a + 1 } else { h.a };
                    let b = if h.right { h.b - 1 } else { h.b };
                    tui::inlay(frame, h.pos, hints.labels[a..b], tui::INHERIT, hint_kind(h.kind));
                } else if (layer == -1 && h.left) || (layer == -2 && h.right) {
                    tui::inlay(frame, h.pos, " ", tui::INHERIT, tui::InlayKind.Padding);
                }
            }
        }
    }
    if preferences.highlights {
        for &win in highlight_windows { if win.view == view { win.visible = true; } }
        for r in document_highlights(index, view) { tui::highlight(frame, r.anchor, r.head, "ui.highlight"); }
    }
    if file != buffer.path { return; }
    if snippet::running(active) {
        var stops: hx::Range[>..] = [];
        snippet::highlighted(active, stops);
        for r in stops { tui::highlight(frame, r.anchor, r.head, "tabstop"); }
    }
}
