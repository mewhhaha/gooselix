namespace svc;

import lsp.services;
import tui.buffer;

fn decorate(frame: tui::Frame&, file: const u8[:]) {
    for entry in diagnostics.entries {
        if diagnostic::field(diagnostics, entry.path) == file {
            tui::diagnostic(frame, entry.line, entry.start, entry.end, entry.level);
        }
    }
    let current = dap::current_line(file);
    let source = dap::find_source(file);
    var active = false;
    for point in dap::points.entries {
        if point.source != source { continue; }
        tui::breakpoint(frame, point.line, point.verified, point.line == current);
        if point.line == current { active = true; }
    }
    if current >= 0 && !active { tui::breakpoint(frame, current, true, true); }
    if file != buffer.path { return; }
    for h in git_diff.hunks {
        tui::hunk(frame, h.after_start, h.after_end, vcs::kind(h));
    }
    for color in colors {
        tui::document_color(frame, color.start, color.end, color.r, color.g, color.b, color.a);
    }
    if inlay_hints {
        for h in hints.items { tui::inlay(frame, h.pos, hints.labels[h.a..h.b]); }
    }
}
