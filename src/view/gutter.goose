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

fn last_line_empty(text: const u8[:], opts: const Options&) -> bool {
    if opts.unseen > 0 { opts.last_empty } else { text.len == 0 || text[text.len-1] == '\n' }
}

fn gutter_width(lines: i64, last_empty: bool, width: i64, opts: const Options&) -> i64 {
    let numbered = if last_empty { lines - 1 } else { lines };
    let number_width = max(count_digits(numbered), opts.min_line_width);
    let size = layout_size(opts.layout, LAYOUT_GUTTERS);
    if size >= width { return 0; }
    var total = if size == 0 { 0 } else { size + (number_width-1)*opts.layout.gutter_numbers };
    for id in opts.gutters { total += if GUTTERS[id].value == Gutter.LineNumbers { number_width } else { 1 }; }
    if total < width { total } else { 0 }
}

// A diagnostic without a severity counts as a warning, but only leads the
// line when no other diagnostic names one.
fn severity_rank(d: const Diagnostic&) -> i64 { if d.level_present { d.severity } else { 5 } }

fn severity_scope(severity: i64) -> const u8[:] {
    match severity { 1 => "error", 2 => "warning", 3 => "info", _ => "hint", }
}

fn diagnostic_scope(severity: i64) -> const u8[:] {
    match severity {
        1 => "diagnostic.error", 2 => "diagnostic.warning",
        3 => "diagnostic.info", _ => "diagnostic.hint",
    }
}

fn gutter_mark(f: Frame&, x: i64, y: i64, line: i64, base: Style, focused: bool = true) {
    for b in f.breakpoints {
        if focused && b.line == line && b.active {
            put(f, x, y, "▶", 1, patch(base, get_style(f.theme, "ui.debug.active")));
            return;
        }
    }
    for b in f.breakpoints {
        if b.line == line && !b.frame_only {
            let scope = if b.condition { "error" } else if b.log { "info" } else { "ui.debug.breakpoint" };
            var style = patch(base, get_style(f.theme, scope));
            if b.condition && b.log { style.underline = 1; }
            put(f, x, y, if b.verified { "●" } else { "◯" }, 1, style);
            return;
        }
    }
    var severity = 6;
    var low = 0;
    var high = f.diagnostics.len;
    while low < high {
        let mid = low+(high-low)/2;
        if f.diagnostics[mid].line < line { low = mid+1; } else { high = mid; }
    }
    while low < f.diagnostics.len && f.diagnostics[low].line == line {
        let d = f.diagnostics[low];
        if !d.in_gutter { break; }
        severity = min(severity, severity_rank(d));
        low += 1;
    }
    if severity == 5 { severity = 2; }
    if severity <= 4 {
        put(f, x, y, "●", 1, patch(base, get_style(f.theme, severity_scope(severity))));
    }
}

fn gutter_diff(f: Frame&, x: i64, y: i64, row: i64, first: bool, base: Style) {
    var low = 0;
    var high = f.hunks.len;
    while low < high {
        let mid = low+(high-low)/2;
        if f.hunks[mid].past <= row { low = mid+1; } else { high = mid; }
    }
    for h in f.hunks[low..] {
        if row < h.first { break; }
        if row < h.past && (!h.removed || first) {
            let name: const u8[:] = if h.removed { "diff.minus.gutter" }
                else if h.added { "diff.plus.gutter" } else { "diff.delta.gutter" };
            put(f, x, y, if h.removed { "▔" } else { "▍" }, 1, patch(base, get_style(f.theme, name)));
            return;
        }
    }
}

let DEFAULT_GUTTERS: u8[5] = [0, 1, 2, 1, 3];

struct GutterRow {
    line: i64,
    current: i64, // the line with the cursor
    selected: bool = true,
    first: bool = true, // not a continuation of a wrapped line
    empty_last: bool = false,
    relative: bool = false,
    code_action: bool = false,
    focused: bool = true,
}

fn gutter(f: Frame&, a: Rect, row: GutterRow, layout: const u8[:] = DEFAULT_GUTTERS) {
    if a.width < layout.len || layout.len == 0 { return; }
    // The gutter follows the pane's selections even while it is inactive.
    // Only the focused pane uses relative numbers and a selected line number.
    let base = patch(cell_at(f, a.x, a.y).style, get_style(f.theme, if row.first {
        if row.selected { "ui.gutter.selected" } else { "ui.gutter" }
    } else {
        if row.selected { "ui.gutter.selected.virtual" } else { "ui.gutter.virtual" }
    }));
    fill(f, a, base);
    var numbers = 0;
    for id in layout { if GUTTERS[id].value == Gutter.LineNumbers { numbers += 1; } }
    let width = 1+(a.width-layout.len)/max(1, numbers);
    var x = a.x;
    for id in layout {
        let kind = GUTTERS[id].value;
        match kind {
            Diagnostics => if row.first { gutter_mark(f, x, a.y, row.line, base, row.focused); },
            LineNumbers => if row.first {
                let style = patch(base, get_style(f.theme,
                    if row.focused && row.selected && !row.empty_last { "ui.linenr.selected" } else { "ui.linenr" }));
                let slot = rect(x, a.y, width, 1);
                fill(f, slot, style);
                var label: u8[>..] = [];
                if row.empty_last { label.push('~'); }
                else if row.focused && row.relative && row.line != row.current { format(label, abs(row.line-row.current)); }
                else { format(label, row.line+1); }
                let _ = set_right(f, slot, label, style);
            },
            Diff => gutter_diff(f, x, a.y, row.line, row.first, base),
            CodeActionHint => if row.first && row.focused && row.code_action && row.line == row.current {
                put(f, x, a.y, "⋮", 1, patch(base, get_style(f.theme, "ui.text")));
            },
            Spacer => {},
        }
        x += if kind == Gutter.LineNumbers { width } else { 1 };
    }
}
