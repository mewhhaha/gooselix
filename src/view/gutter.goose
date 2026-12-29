// Port of helix-view/src/gutter.rs. Gutter order is diagnostics, spacer,
// line numbers, spacer and version-control diff, just as in Helix.
namespace tui;
import std;
import tui.buffer;
import tui.text;

fn count_digits(n: i64) -> i64 {
    var count = 1;
    var x = n;
    while x >= 10 { count += 1; x /= 10; }
    count
}

fn gutter_width(lines: i64, last_empty: bool, width: i64, opts: const Options&) -> i64 {
    if !opts.line_numbers { return 0; }
    let numbered = if last_empty { lines - 1 } else { lines };
    let total = 4 + max(count_digits(numbered), clamp(opts.min_line_width, 1, 64));
    if total < width { total } else { 0 }
}

fn severity_scope(severity: i64) -> const u8[:] {
    match severity { 1 => "error", 2 => "warning", 3 => "info", _ => "hint", }
}

fn diagnostic_scope(severity: i64) -> const u8[:] {
    match severity {
        1 => "diagnostic.error", 2 => "diagnostic.warning",
        3 => "diagnostic.info", _ => "diagnostic.hint",
    }
}

fn gutter_mark(f: Frame&, x: i64, y: i64, line: i64, base: Style) {
    for b in f.breakpoints {
        if b.line == line && b.active {
            put(f, x, y, "▶", 1, patch(base, get_style(f.theme, "ui.debug.active")));
            return;
        }
    }
    for b in f.breakpoints {
        if b.line == line {
            let style = patch(base, get_style(f.theme, "ui.debug.breakpoint"));
            put(f, x, y, if b.verified { "●" } else { "◯" }, 1, style);
            return;
        }
    }
    var severity = 5;
    for d in f.diagnostics { if d.line == line { severity = min(severity, d.severity); } }
    if severity <= 4 {
        put(f, x, y, "●", 1, patch(base, get_style(f.theme, severity_scope(severity))));
    }
}

fn gutter(f: Frame&, a: Rect, row: i64, current: i64, selected: bool,
          first: bool, empty_last: bool, relative: bool) {
    if a.width < 5 { return; }
    let base = themed(f, if first {
        if selected { "ui.gutter.selected" } else { "ui.gutter" }
    } else {
        if selected { "ui.gutter.selected.virtual" } else { "ui.gutter.virtual" }
    });
    fill(f, a, base);
    if first {
        gutter_mark(f, a.x, a.y, row, base);
        let style = patch(base, get_style(f.theme,
            if selected && !empty_last { "ui.linenr.selected" } else { "ui.linenr" }));
        let number_area = rect(a.x + 2, a.y, a.width - 4, 1);
        fill(f, number_area, style);
        var label: u8[>..] = [];
        if empty_last { label.push('~'); }
        else if relative && row != current { format(label, abs(row - current)); }
        else { format(label, row + 1); }
        let _ = set_right(f, number_area, label, style);
    }
    for h in f.hunks {
        if row >= h.first && row < h.past && (!h.removed || first) {
            let name: const u8[:] = if h.removed { "diff.minus.gutter" }
                else if h.added { "diff.plus.gutter" } else { "diff.delta.gutter" };
            put(f, right(a) - 1, a.y, if h.removed { "▔" } else { "▍" },
                1, patch(base, get_style(f.theme, name)));
            break;
        }
    }
}
