namespace svc;

import lsp.services;
import tui.buffer;

fn decorate(frame: tui::Frame&, file: const u8[:]) {
    for entry in diagnostics.entries {
        if diagnostic::field(diagnostics, entry.path) == file {
            tui::diagnostic(frame, entry.line, entry.start, entry.end, entry.level,
                            diagnostic::field(diagnostics, entry.message));
        }
    }
    let current = dap::current_line(file);
    let source = dap::find_source(file);
    var has_breakpoint = false;
    for point in dap::points.entries {
        if point.source != source { continue; }
        tui::breakpoint(frame, point.line, point.verified, point.line == current);
        if point.line == current { has_breakpoint = true; }
    }
    if current >= 0 && !has_breakpoint { tui::breakpoint(frame, current, true, true); }
    for h in git_hunks(file) {
        tui::hunk(frame, h.after_start, h.after_end, vcs::kind(h));
    }
    if links.len > 0 {
        var ranges: hx::Range[>..] = [];
        document_link_ranges(document_index(file), ranges);
        for r in ranges { tui::highlight(frame, r.anchor, r.head, "markup.link.url"); }
    }
    if file != buffer.path { return; }
    for r in document_highlights { tui::highlight(frame, r.anchor, r.head, "ui.highlight"); }
    if snippet::running(active) {
        for stop in active.stops {
            if stop.end > stop.start { tui::highlight(frame, stop.start, stop.end, "tabstop"); }
        }
    }
    for color in colors {
        tui::document_color(frame, color.start, color.end, color.r, color.g, color.b, color.a);
    }
    if inlay_hints {
        for h in hints.items { tui::inlay(frame, h.pos, hints.labels[h.a..h.b]); }
    }
}
