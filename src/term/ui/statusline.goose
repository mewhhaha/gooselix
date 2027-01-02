// Port of helix-term/src/ui/statusline.rs. Build independently styled
// left, center and right buffers. Keep right-side priority in a narrow pane.
namespace tui;
import std;
import core.chars;
import stdx.path;
import core.syntax;
import tui.text;
import view.gutter;
import term.ui.spinner;

struct StatusContext {
    path: const u8[:], absolute_path: const u8[:], mode: editor::Mode, modified: bool, focused: bool,
    row: i64, column: i64, count: i64, primary: i64, lines: i64,
    text: const u8[:], first: i64, past: i64, base: Style, diagnostics: i64[4] = [0;4],
}

struct StatusSpan { start: i64, end: i64, style: Style }
root struct StatusParts {
    text: u8[>..] = [],
    spans: StatusSpan[>..] = [],
    width: i64 = 0,
}

fn mode_style(f: const Frame&, base: Style, mode: editor::Mode) -> Style {
    let scope: const u8[:] = match mode {
        Normal => "ui.statusline.normal",
        Select => "ui.statusline.select",
        Insert => "ui.statusline.insert",
    };
    patch(base, get_style(f.theme, scope))
}

// The label that the config gives a mode.
fn mode_label(f: const Frame&, opts: const Options&, mode: editor::Mode) -> const u8[:] {
    let c .= opts.status;
    match mode {
        Normal => layout_value(opts.layout, f.layout_bytes, LAYOUT_NORMAL, c.normal),
        Select => layout_value(opts.layout, f.layout_bytes, LAYOUT_SELECT, c.select),
        Insert => layout_value(opts.layout, f.layout_bytes, LAYOUT_INSERT, c.insert),
    }
}

// The name of the file of the pane, as one of the three file elements.
fn status_file(ctx: const StatusContext&, element: StatusElement, out: u8[>..]&) {
    if ctx.path.len == 0 { out.append("[scratch]"); return; }
    if element == StatusElement.FileName { out.append(ctx.path); return; }
    if element == StatusElement.FileBaseName { out.append(path::basename(ctx.path)); return; }
    // A displayed ~/name may also denote a literal subdirectory called "~".
    // Only the document keeps the path that can't be mistaken.
    if ctx.absolute_path.len > 0 { out.append(ctx.absolute_path); return; }
    var full: u8[>..] = [];
    out.append(if path::canonicalize(ctx.path, full) { full[..] } else { ctx.path });
}

fn status_span(parts: StatusParts&, start: i64, style: Style) -> i64 {
    let end = parts.text.len;
    if end > start {
        parts.width += span_width(parts.text[start..end]);
        parts.spans.push(StatusSpan { start: start, end: end, style: style });
    }
    end
}

fn status_diagnostics(f: const Frame&, parts: StatusParts&, base: Style,
                      counts: i64[4], show: const u8[:], workspace: bool) {
    var start = parts.text.len;
    var heading = workspace;
    for id in show {
        if parts.width >= f.bounds.width { break; }
        if counts[id] <= 0 { continue; }
        if heading {
            parts.text.append(" W ");
            start = status_span(parts, start, base);
            heading = false;
        }
        parts.text.append("●");
        start = status_span(parts, start, patch(base, get_style(f.theme, STATUS_SEVERITIES[id].name)));
        format(parts.text, " ", counts[id], " ");
        start = status_span(parts, start, base);
    }
}

// The enclosing LineCache is fresh on any change of revision. For a
// moving selection read its two changed edges, unless the new selection
// itself is shorter. Repeated elements can share this result.
fn selected_length(m: SelectionLength&, text: const u8[:], first: i64, past: i64) -> i64 {
    let a = min(m.first, first);
    let b = max(m.first, first);
    let c = min(m.past, past);
    let d = max(m.past, past);
    if b-a+d-c >= past-first {
        m.count = hx::utf8_length(text[first..past]);
    } else {
        let left = hx::utf8_length(text[a..b]);
        let right = hx::utf8_length(text[c..d]);
        m.count += if first < m.first { left } else { -left };
        m.count += if past > m.past { right } else { -right };
    }
    m.first = first;
    m.past = past;
    m.count
}

fn status_parts(f: const Frame&, ctx: const StatusContext&, length: SelectionLength&, opts: const Options&,
                elements: const u8[:], parts: StatusParts&) {
    let c .= opts.status;
    for id in elements {
        // Only a prefix of each part can be visible, even when the editor
        // configuration repeats an element thousands of times.
        if parts.width >= f.bounds.width { break; }
        let start = parts.text.len;
        let element = STATUS_ELEMENTS[id].value;
        var style = ctx.base;
        match element {
            Mode => {
                let label = mode_label(f, opts, ctx.mode);
                if ctx.focused {
                    format(parts.text, " ", label, " ");
                    if opts.color_modes { style = mode_style(f, ctx.base, ctx.mode); }
                } else { parts.text.resize(start+span_width(label)+2, ' '); }
            },
            Spinner => parts.text.append(spinner(opts.spinner_ms)),
            FileName, FileBaseName, FileAbsolutePath => {
                parts.text.push(' ');
                status_file(ctx, element, parts.text);
                parts.text.push(' ');
            },
            FileModificationIndicator => parts.text.append(if ctx.modified { "[+]" } else { "   " }),
            ReadOnlyIndicator => if opts.read_only { parts.text.append(" [readonly] "); },
            FileEncoding => if opts.encoding.len > 0 && opts.encoding != "utf-8" && opts.encoding != "UTF-8" {
                format(parts.text, " ", opts.encoding, " ");
                // BOM detection stores lower-case UTF labels. Display the
                // canonical spelling used by an explicit :encoding command.
                if starts_with(opts.encoding, "utf-") { to_upper(parts.text[start..]); }
            },
            FileLineEnding => parts.text.append(if opts.crlf { " CRLF " } else { " LF " }),
            FileIndentStyle => if opts.tabs { parts.text.append(" tabs "); } else {
                let indent = if opts.indent_width > 0 { opts.indent_width } else { opts.tab_width };
                format(parts.text, " ", indent, if indent == 1 { " space " } else { " spaces " });
            },
            FileType => {
                let name = if opts.language == GOOSE_LANGUAGE { "goose" } else { syntax::language_name(opts.language) };
                format(parts.text, " ", name, " ");
            },
            Diagnostics => {
                let show = layout_value(opts.layout, f.layout_bytes, LAYOUT_DIAGNOSTICS, c.diagnostics);
                status_diagnostics(f, parts, style, ctx.diagnostics, show, false);
                continue;
            },
            WorkspaceDiagnostics => {
                let show = layout_value(opts.layout, f.layout_bytes, LAYOUT_WORKSPACE, c.workspace_diagnostics);
                status_diagnostics(f, parts, style, opts.workspace_diagnostics, show, true);
                continue;
            },
            Selections => if ctx.count <= 1 { parts.text.append(" 1 sel "); } else {
                format(parts.text, " ", ctx.primary+1, "/", ctx.count, " sels ");
            },
            PrimarySelectionLength => {
                let n = selected_length(length, ctx.text, ctx.first, ctx.past);
                format(parts.text, " ", n, if n == 1 { " char " } else { " chars " });
            },
            Position => format(parts.text, " ", ctx.row+1, ":", ctx.column+1, " "),
            Separator => {
                parts.text.append(layout_value(opts.layout, f.layout_bytes, LAYOUT_SEPARATOR, c.separator));
                style = patch(ctx.base, get_style(f.theme, "ui.statusline.separator"));
            },
            PositionPercentage => format(parts.text, (ctx.row+1)*100/max(1, ctx.lines), "%"),
            TotalLineNumbers => format(parts.text, " ", ctx.lines, " "),
            Spacer => parts.text.push(' '),
            VersionControl => parts.text.append(opts.branch),
            Register => if opts.register > 0 {
                parts.text.append(" reg=");
                push_utf8(parts.text, opts.register);
                parts.text.push(' ');
            },
            CurrentWorkingDirectory => {
                var cwd: u8[>..] = [];
                if path::working_dir(cwd) { parts.text.append(path::basename(cwd)); }
            },
            CodeActionHint => if opts.code_action_hint { parts.text.append(" ⋮ "); },
        }
        let _ = status_span(parts, start, style);
    }
}

fn display_status(f: Frame&, x: i64, y: i64, width: i64, parts: const StatusParts&) {
    var used = 0;
    for span in parts.spans {
        if used >= width { break; }
        let text = parts.text[span.start..span.end];
        used += set_string(f, x+used, y, text, width-used, span.style, true, true);
    }
}

fn statusline(f: Frame&, length: SelectionLength&, a: Rect, path: const u8[:], mode: editor::Mode,
              modified: bool, focused: bool, row: i64, column: i64,
              count: i64, primary: i64, opts: const Options&,
              lines: i64 = 1, text: const u8[:] = "", absolute_path: const u8[:] = "",
              first: i64 = 0, past: i64 = -1) {
    if area(a) == 0 { return; }
    let base = get_style(f.theme, if focused { "ui.statusline" } else { "ui.statusline.inactive" });
    set_style(f, a, base);
    var context = StatusContext {
        path: path, absolute_path: absolute_path, mode: mode, modified: modified,
        focused: focused, row: row, column: column,
        count: count, primary: primary, lines: lines, base: base,
        text: text, first: first, past: if past < 0 { text.len } else { past }, ..
    };
    if f.document_diagnostics[0] >= 0 { context.diagnostics = f.document_diagnostics; }
    else {
        for d in f.diagnostics { context.diagnostics[if d.level_present { d.severity-1 } else { 3 }] += 1; }
    }
    var lhs = StatusParts {};
    var rhs = StatusParts {};
    var middle = StatusParts {};
    status_parts(f, context, length, opts, layout_value(opts.layout, f.layout_bytes, LAYOUT_LEFT, opts.status.left),
                 lhs);
    status_parts(f, context, length, opts, layout_value(opts.layout, f.layout_bytes, LAYOUT_RIGHT, opts.status.right),
                 rhs);
    status_parts(f, context, length, opts, layout_value(opts.layout, f.layout_bytes, LAYOUT_CENTER, opts.status.center), middle);
    let rw = min(rhs.width, a.width);
    let lw = min(lhs.width, a.width-rw);
    let mw = min(middle.width, max(0, a.width-2*max(lw, rw)-2));
    display_status(f, a.x, a.y, lw, lhs);
    display_status(f, right(a)-rw, a.y, rw, rhs);
    display_status(f, a.x+a.width/2-mw/2, a.y, mw, middle);
}
