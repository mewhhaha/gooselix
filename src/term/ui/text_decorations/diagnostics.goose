// Port of helix-view/src/annotations/diagnostics.rs and
// helix-term/src/ui/text_decorations/diagnostics.rs. The layout pass
// reserves virtual rows before painting. Source graphemes take precedence
// when a narrow message extends into the following document row.
namespace tui;
import std;
import os;
import core.graphemes;
import core.line_ending;
import term.ui.inline;
import term.ui.annotations;
import tui.text;
import tui.widgets.reflow;
import view.gutter;

struct DiagnosticNote {
    index: i64,
    anchor: i64,
    first: i64,
    past: i64,
    stack_severity: i64,
}

struct DiagnosticLine {
    first: i64 = 0,
    past: i64 = 0,
    height: i64 = 0,
    painted: i64 = 0,
    eol: i64 = -1,
    branch: bool = false,
}

root struct DiagnosticLayout {
    skip: i64 = 0,
    max_start: i64 = 0,
    lines: DiagnosticLine[>..] = [],
    notes: DiagnosticNote[>..] = [],
    parts: TextLine[>..] = [],
}

fn first_diagnostic(entries: const Diagnostic[:], byte: i64) -> i64 {
    var low = 0;
    var high = entries.len;
    while low < high {
        let mid = low + (high-low)/2;
        if entries[mid].start < byte { low = mid+1; } else { high = mid; }
    }
    low
}

fn diagnostic_text(f: const Frame&, d: Diagnostic) -> const u8[:] {
    trim(f.labels[d.message_start..d.message_end])
}

// Paragraph renders unexpanded tabs with width zero. Keep them during
// reflow as word boundaries, then skip the empty glyph in the output.
fn diagnostic_paragraph(f: Frame&, body: Rect, y: i64, limit: i64, text: const u8[:],
                        style: Style, lines: TextLine[>..]&) -> i64 {
    let width = min(body.width, 100);
    let _ = wrap_text(text, width, true, lines, limit-y);
    for row, i in lines {
        var x = right(body)-row.width;
        var p = row.start;
        while p < row.end {
            let tab = find(text[p..row.end], "\t");
            let end = if tab < 0 { row.end } else { p+tab };
            x += set_string(f, x, y+i, text[p..end], right(body)-x, style);
            p = end+1;
        }
    }
    y+lines.len
}

// EditorView::render_diagnostics is the original right-aligned panel.
// It is only active when both inline diagnostics and end-of-line summaries
// have been disabled. Its unoccupied cells retain the document underneath.
fn diagnostic_panel(f: Frame&, body: Rect, cursor: i64, c: InlineDiagnostics) {
    if c.cursor_line > 0 || c.other_lines > 0 || c.end_of_line > 0 || f.diagnostics.len == 0 { return; }
    let limit = min(bottom(body), body.y+16);
    let base = patch(base_style(), get_style(f.theme, "ui.background"));
    var lines: TextLine[>..] = [];
    var code: u8[>..] = [];
    var y = body.y+1;
    for d in f.diagnostics {
        if y >= limit || d.start > cursor { break; }
        if d.end < cursor { continue; }
        let level = if d.level_present { d.severity } else { 2 };
        let style = patch(base, get_style(f.theme, severity_scope(level)));
        let message = f.labels[d.message_start..d.message_end];
        y = diagnostic_paragraph(f, body, y, limit, message, style, lines);
        if d.code_end > d.code_start && y < limit {
            code.clear();
            format(code, "(", f.labels[d.code_start..d.code_end], ")");
            y = diagnostic_paragraph(f, body, y, limit, code, style, lines);
        }
    }
}

// helix-view/src/handlers/diagnostics.rs waits 350 ms after moving to
// a different logical line. Keep the ordinary filter in force while the
// user moves and request another frame only when messages need expanding.
fn diagnostic_timeout(f: const Frame&) -> i64 {
    if f.diagnostic_tick < 0 { return -1; }
    max(0, (f.diagnostic_tick-clock_ns()+999999)/1000000)
}

// The debounce belongs to the view. Changing keyboard focus must not
// restart the delay or hide diagnostics in a different split.
fn cursor_diagnostics(f: Frame&, vp: Viewport&, view: i64, line: i64, now: i64,
                      paused: bool = false, report: i64 = 0) -> bool {
    f.diagnostic_wake = false;
    f.diagnostic_due = -1;
    let timer .= vp.diagnostic;
    let changed = timer.report != report;
    timer.report = report;
    if paused { return false; }
    if view < 0 { return true; }
    // DiagnosticEvent::Refresh postpones only an outstanding debounce.
    if view != timer.view || line != timer.line || (changed && now < timer.due) {
        timer = DiagnosticClock { view: view, line: line, due: now+350000000, report: report };
    }
    if now >= timer.due { return true; }
    f.diagnostic_due = timer.due;
    if f.diagnostic_settle < 0 || timer.due < f.diagnostic_settle { f.diagnostic_settle = timer.due; }
    false
}

// Helix draws a frame after each delay, with or without diagnostics. Only
// an event that changed something without a frame makes that visible.
fn show_when_settled(f: Frame&) {
    if f.diagnostic_settle <= clock_ns() { return; }
    f.diagnostic_tick = if f.diagnostic_tick < 0 { f.diagnostic_settle } else { min(f.diagnostic_tick, f.diagnostic_settle) };
}

fn show_diagnostic_now(vp: Viewport&, view: i64, line: i64, cursor: i64) {
    vp.diagnostic = DiagnosticClock { view: view, line: line, due: 0, .. };
    touch_annotations(vp, cursor, true);
}

fn wake_diagnostics(f: Frame&) {
    if f.diagnostic_due < 0 { return; }
    f.diagnostic_wake = true;
    if f.diagnostic_tick < 0 || f.diagnostic_due < f.diagnostic_tick {
        f.diagnostic_tick = f.diagnostic_due;
    }
}

// InlineDiagnosticsConfig::text_fmt. The annotation reserves height from
// the source anchor. The decoration paints from the first text column,
// after its connector. Near the right edge both use min-diagnostic-width.
fn diagnostic_width(anchor: i64, width: i64, max_start: i64, c: InlineDiagnostics) -> i64 {
    max(1, if anchor > max_start { c.min_diagnostic_width } else { width-anchor-c.prefix_len })
}

fn diagnostic_lines(parts: TextLine[>..]&, message: const u8[:], room: i64,
                    max_wrap: i64, measure: bool = false) -> i64 {
    let maximum = min(max_wrap, room/4);
    // An empty message still takes a row.
    if message.len == 0 && !measure { parts.push(TextLine { .. }); }
    var lines = if message.len == 0 { 1 } else { 0 };
    var first = 0;
    while first < message.len {
        let end = hx::line_end(message, first);
        while first <= end {
            let at = wrap_break(message, first, end, 0, room, true, maximum, 4, []);
            if !measure { parts.push(TextLine { start: first, end: min(at, end), .. }); }
            lines += 1;
            first = at;
        }
        if end == message.len { break; }
        first = hx::next_grapheme(message, end, true);
    }
    lines
}

// Until the cursor has rested on its line, the fork applies the lesser of both
// filters. Its order starts with disable, then rises from hint to error.
fn settling_filter(c: InlineDiagnostics) -> i64 {
    if c.cursor_line == 0 || c.other_lines == 0 { 0 } else { max(c.cursor_line, c.other_lines) }
}

// Both scrolling and drawing must reserve exactly the same rows.
// During movement the caller needs only the resulting height.
fn measure_diagnostic_row(layout: DiagnosticLayout&, entries: const Diagnostic[:], labels: const u8[:],
                          hints: const Inlay[:], index: i64&, text: const u8[:], row: VisualLine,
                          width: i64, left: i64, current: bool, opts: const Options&,
                          expanded: bool, measure: bool = false) -> DiagnosticLine, bool {
    var wake = false;
    let c = opts.diagnostics;
    let minimum = max(1, c.min_diagnostic_width);
    let enabled = width >= minimum+c.prefix_len && width > c.prefix_len+1;
    layout.max_start = max(0, width-max(2, minimum)-c.prefix_len);
    let filter = if !enabled { 0 } else if !current { c.other_lines }
                 else if expanded { c.cursor_line } else { settling_filter(c) };
    var line = DiagnosticLine { first: layout.notes.len, .. };
    var count = 0;
    var stack_severity = 4;
    var p = row.start;
    var col = row.prefix;
    var hint = row_hints(hints, row);
    while index < entries.len && entries[index].start < row.end {
        let id = index;
        index += 1;
        let d = entries[id];
        if d.start < row.start { continue; }
        // Count real and virtual columns separately. An inlay (including
        // a color swatch) at the same byte precedes the source anchor.
        while p < d.start && p < row.line_end && col < left+width {
            col += inlay_width(hints, hint, p, col, opts.tab_width);
            let after = hx::next_grapheme(text, p, true);
            col += source_width(text, p, col, opts.tab_width, after, hints, hint);
            p = after;
        }
        col += inlay_width(hints, hint, p, col, opts.tab_width);
        let anchor = col-left;
        if p != d.start || anchor < 0 || anchor >= width { continue; }
        if current && enabled && !expanded && (d.severity > filter) != (d.severity > c.cursor_line) {
            // A frame only needs waking if the active line has a
            // message that changes its placement after the delay.
            wake = true;
        }
        if d.severity > filter {
            if d.severity <= c.end_of_line && (line.eol < 0 || severity_rank(d) <= severity_rank(entries[line.eol])) {
                line.eol = id;
            }
            continue;
        }
        if count >= c.max_diagnostics { continue; }
        let message = trim(labels[d.message_start..d.message_end]);
        let at = min(anchor, layout.max_start)+c.prefix_len+1;
        let first = layout.parts.len;
        let room = diagnostic_width(at, width, layout.max_start, c);
        let reserved = diagnostic_width(anchor, width, layout.max_start, c);
        count += 1;
        if anchor > layout.max_start { line.branch = true; }
        if measure {
            line.height += diagnostic_lines(layout.parts, message, reserved, c.max_wrap, true);
            continue;
        }
        let painted = diagnostic_lines(layout.parts, message, room, c.max_wrap);
        if anchor >= layout.max_start { stack_severity = min(stack_severity, d.severity); }
        layout.notes.push(DiagnosticNote { index: id, anchor: anchor,
            first: first, past: layout.parts.len, stack_severity: stack_severity });
        line.painted += painted;
        line.height += if reserved == room || painted == 1 { painted }
                       else { diagnostic_lines(layout.parts, message, reserved, c.max_wrap, true) };
    }
    line.past = layout.notes.len;
    if line.branch { line.height += 1; line.painted += 1; }
    return line, wake;
}

fn measure_diagnostics(layout: DiagnosticLayout&, f: Frame&, text: const u8[:],
                       rows: const VisualLine[:], body: Rect, left: i64, cursor: i64,
                       focused: bool, opts: const Options&, expanded: bool = true, skip: i64 = 0) {
    let c = opts.diagnostics;
    if rows.len == 0 || f.diagnostics.len == 0 ||
       (c.end_of_line == 0 && c.cursor_line == 0 && c.other_lines == 0) { return; }
    var index = first_diagnostic(f.diagnostics, rows[0].start);
    var y = 0;
    for row, i in rows {
        if i >= body.height+max(0, skip) { break; }
        let current = in_row(row, cursor);
        if focused && current && opts.follow_cursor {
            let below = clamp(opts.scrolloff, 0, body.height/2);
            layout.skip = max(0, y+1+below-body.height);
        }
        let line, wake = measure_diagnostic_row(layout, f.diagnostics, f.labels, f.inlays, index, text,
                                                row, body.width, left, current, opts, expanded);
        if wake { wake_diagnostics(f); }
        layout.lines.push(line);
        y += 1+line.height;
    }
}

fn inline_style(f: const Frame&, severity: i64) -> Style {
    let name = match severity {
        1 => "error.diagnostic.inline", 2 => "warning.diagnostic.inline",
        3 => "info.diagnostic.inline", _ => "hint.diagnostic.inline",
    };
    get_style(f.theme, name)
}

// Decorations keep what the cursor line and column painted below them.
fn decorate(f: Frame&, x: i64, y: i64, glyph: const u8[:], style: Style, source: i64 = -1) {
    put(f, x, y, glyph, 1, patch(cell_at(f, x, y).style, style), source);
}

fn draw_eol_message(f: Frame&, body: Rect, d: Diagnostic, y: i64, col: i64) {
    var x = body.x+col+1;
    if x < body.x || x >= right(body) || y < body.y || y >= bottom(body) { return; }
    let style = inline_style(f, d.severity);
    let text = f.labels[d.message_start..d.message_end];
    var pos = 0;
    while pos < text.len && x < right(body) {
        let end = hx::line_end(text, pos);
        let room = right(body)-x;
        let line = text[pos..end];
        // Helix keeps the last column for the ellipsis, which it draws in
        // the style that is already there, even if the text would just fit.
        if span_width(line) >= room {
            let n = set_string(f, x, y, line, room-1, style, true, true);
            put(f, x+n, y, "…", 1, f.cells[y*f.bounds.width+x+n].style);
            break;
        }
        x += set_string(f, x, y, line, room, style, true, true)+2;
        pos = hx::next_grapheme(text, end);
    }
}

// Blank cells of a message have the style of whitespace in the text.
fn draw_message_line(f: Frame&, x: i64, y: i64, text: const u8[:], room: i64, style: Style, ended: bool) {
    let whitespace = get_style(f.theme, "ui.virtual.whitespace");
    let n = set_string(f, x, y, text, room, style, true);
    // The document formatter emits a blank grapheme for each line ending.
    if ended && n < room { decorate(f, x+n, y, " ", patch(style, whitespace)); }
    for i in y*f.bounds.width+x..y*f.bounds.width+x+n {
        let cell .= f.cells[i];
        let ch = if cell.size == 0 { cell.glyph } else { hx::char_at(f.glyphs, cell.glyph) };
        if cell.width > 0 && hx::char_is_whitespace(ch) { cell.style = patch(cell.style, whitespace); }
    }
}

fn diagnostic_branch(f: Frame&, area: Rect, notes: const DiagnosticNote[:], start: i64, y: i64) {
    if y < area.y || y >= bottom(area) { return; }
    var end = notes[notes.len-1].anchor;
    var severity = f.diagnostics[notes[notes.len-1].index].severity;
    decorate(f, area.x+end, y, "┘", inline_style(f, severity));
    for i in 1..notes.len {
        let n = notes[notes.len-i-1];
        if n.anchor < start { break; }
        severity = min(severity, f.diagnostics[n.index].severity);
        if n.anchor == end { continue; }
        let style = inline_style(f, severity);
        for x in n.anchor+1..end { decorate(f, area.x+x, y, "─", style); }
        decorate(f, area.x+n.anchor, y, if n.anchor == start { "├" } else { "┴" }, style);
        end = n.anchor;
    }
    if end > start {
        let style = inline_style(f, severity);
        for x in start+1..end { decorate(f, area.x+x, y, "─", style); }
        decorate(f, area.x+start, y, "┌", style);
    }
}

fn draw_diagnostics(f: Frame&, layout: const DiagnosticLayout&, line: DiagnosticLine,
                    body: Rect, gutter: i64, y: i64, col: i64, c: InlineDiagnostics) {
    if line.eol >= 0 { draw_eol_message(f, body, f.diagnostics[line.eol], y, col); }
    if line.painted == 0 || y+line.painted < body.y || y+1 >= bottom(body) { return; }
    let notes = layout.notes[line.first..line.past];
    let start = layout.max_start;
    let first = y+1;
    var row = first;
    if line.branch {
        diagnostic_branch(f, body, notes, start, row);
        row += 1;
    }
    var previous = if line.branch { start } else { body.width };
    for off in notes.len {
        let i = notes.len-1-off;
        let n = notes[i];
        let d = f.diagnostics[n.index];
        let anchor = min(n.anchor, start);
        let style = inline_style(f, d.severity);
        let stacked = i > 0 && min(notes[i-1].anchor, start) == anchor;
        if anchor != previous {
            for at in max(first, body.y)..min(row, bottom(body)) {
                decorate(f, body.x+anchor, at, "│", style, d.start);
            }
        }
        let next = if !stacked { d.severity }
                   else if line.branch && anchor == start { notes[i-1].stack_severity }
                   else { f.diagnostics[notes[i-1].index].severity };
        let join = inline_style(f, min(next, d.severity));
        if row >= body.y && row < bottom(body) {
            decorate(f, body.x+anchor, row, if stacked { "├" } else { "└" }, join, d.start);
            for j in c.prefix_len { decorate(f, body.x+anchor+j+1, row, "─", style, d.start); }
        }
        let text = diagnostic_text(f, d);
        let x = body.x+anchor+1+c.prefix_len;
        let end = row+n.past-n.first;
        for at in max(row, body.y)..min(end, bottom(body)) {
            if at > row && stacked { decorate(f, body.x+anchor, at, "│", inline_style(f, next), d.start); }
            let part = layout.parts[n.first+at-row];
            let ended = at+1 == end || layout.parts[n.first+at-row+1].start > part.end;
            draw_message_line(f, x, at, text[part.start..part.end], right(body)-x, style, ended);
            for cell in body.x-gutter..right(body) {
                f.cells[at*f.bounds.width+cell].source = d.start as i32;
            }
        }
        row = end;
        previous = anchor;
    }
    // The last painted message may run into a subsequent source row beyond
    // the reserved height. That row's own text decides where a click lands.
    for at in max(first+line.height, body.y)..min(row, bottom(body)) {
        let origin = at*f.bounds.width;
        for &cell in f.cells[origin+body.x-gutter..origin+right(body)] { cell.source = -1; }
    }
    // Include blank cells, branches and gutters.
    if notes.len > 0 {
        let anchor = f.diagnostics[notes[0].index].start;
        for at in max(first, body.y)..min(first+line.height, bottom(body)) {
            let origin = at*f.bounds.width;
            for &cell in f.cells[origin+body.x-gutter..origin+right(body)] {
                cell.source = virtual_source(if cell.source < 0 { anchor } else { cell.source });
            }
        }
    }
}
