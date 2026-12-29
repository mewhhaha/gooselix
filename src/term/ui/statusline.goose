// Port of helix-term/src/ui/statusline.rs. As in Helix the right-hand
// status elements have priority over the filename on narrow splits.
namespace tui;
import std;
import tui.text;
import view.gutter;
import term.ui.spinner;

fn mode_title(mode: const u8[:]) -> const u8[:] {
    if mode == "insert" { return " INS "; }
    if mode == "select" { return " SEL "; }
    " NOR "
}

fn mode_style(f: const Frame&, base: Style, mode: const u8[:]) -> Style {
    let scope: const u8[:] = if mode == "insert" { "ui.statusline.insert" }
        else if mode == "select" { "ui.statusline.select" } else { "ui.statusline.normal" };
    patch(base, get_style(f.theme, scope))
}

fn statusline(f: Frame&, a: Rect, path: const u8[:], mode: const u8[:],
              modified: bool, focused: bool, row: i64, column: i64,
              count: i64, primary: i64, opts: const Options&) {
    if area(a) == 0 { return; }
    let base = themed(f, if focused { "ui.statusline" } else { "ui.statusline.inactive" });
    fill(f, a, base);
    var warnings = 0;
    var errors = 0;
    for d in f.diagnostics {
        if d.severity == 1 { errors += 1; }
        if d.severity == 2 { warnings += 1; }
    }
    var right_text: u8[>..] = [];
    if warnings > 0 { format(right_text, "● ", warnings, " "); }
    let warning_width = text_width(right_text);
    if errors > 0 { format(right_text, "● ", errors, " "); }
    if count <= 1 { right_text.append(" 1 sel "); }
    else { format(right_text, " ", primary + 1, "/", count, " sels "); }
    if opts.register > 0 {
        right_text.append(" reg=");
        push_utf8(right_text, opts.register);
        right_text.push(' ');
    }
    format(right_text, " ", row + 1, ":", column + 1, " ");
    let rw = min(a.width, text_width(right_text));
    let right_x = right(a) - rw;
    let _ = set_string(f, right_x, a.y, right_text, rw, base);
    if warnings > 0 { set_style(f, rect(right_x, a.y, 1, 1), get_style(f.theme, "warning")); }
    if errors > 0 && warning_width < rw {
        set_style(f, rect(right_x + warning_width, a.y, 1, 1), get_style(f.theme, "error"));
    }

    var left: u8[>..] = [];
    left.append(spinner(opts.spinner_ms));
    left.push(32);
    left.append(if path.len == 0 { "[scratch]" } else { path });
    left.push(' ');
    if opts.read_only { left.append(" [readonly] "); }
    if modified { left.append("[+]"); }
    if opts.branch.len > 0 { format(left," ",opts.branch," "); }
    let available = a.width - rw;
    if focused {
        let style = if opts.color_modes { mode_style(f, base, mode) } else { base };
        let _ = set_string(f, a.x, a.y, mode_title(mode), available, style);
    }
    let _ = set_string(f, a.x + 5, a.y, left, available - 5, base);
}
