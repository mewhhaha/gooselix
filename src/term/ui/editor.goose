// Port of helix-term/src/ui/editor.rs. Each view is composed into the
// shared terminal buffer. Entry points never write to the terminal directly.
namespace tui;
import std;
import os;
import term.ui.editor.render_cache;
import term.ui.text_decorations.diagnostics;
import core.line_ending;
import core.selection;
import view.tree;
import view.gutter;
import tui.terminal;
import term.ui.document;
import term.ui.statusline;
import term.ui.prompt;
import term.ui.picker;
import term.ui.info;
import term.ui.completion;
import term.ui.syntax;
import term.ui.color;

fn right_border(f: Frame&, a: Rect) {
    if right(a) >= f.bounds.width { return; }
    let border = get_style(f.theme, "ui.window");
    for y in a.y..bottom(a) { put(f, right(a), y, "│", 1, patch(cell_at(f, right(a), y).style, border)); }
}

fn draw_view(f: Frame&, area: Rect, vp: Viewport&, text: const u8[:],
             ranges: const hx::Range[:], primary: i64, path: const u8[:],
             mode: editor::Mode, modified: bool, focused: bool, opts: const Options&,
             absolute_path: const u8[:] = "") {
    let a = intersection(area, f.bounds);
    if a.width <= 0 {
        // A pane without room for text still separates its neighbors.
        if area.width == 0 { right_border(f, area); }
        clear_decorations(f);
        return;
    }
    let index = clamp(primary, 0, max(0, ranges.len - 1));
    // Both live selections and provisional completion selections pass
    // through ensure_invariants, so their endpoints are grapheme boundaries.
    let cursor = if ranges.len == 0 { 0 } else { hx::cursor(text, ranges[index], true) };
    measure_document(text, vp.cache, cursor, opts);
    let lines = vp.cache.lines;
    let size = text.len+opts.unseen;
    vp.gutter = gutter_width(lines, last_line_empty(text, opts), a.width, opts);
    let body = clip_left(clip_bottom(a, 1), vp.gutter);
    let resized = vp.refresh == ViewRefresh.Ensure ||
        (!focused && vp.refresh == ViewRefresh.Automatic && (vp.width != body.width || vp.height != body.height));
    vp.refresh = ViewRefresh.Automatic;
    vp.width = body.width;
    vp.height = body.height;
    if vp.width > 0 && vp.height > 0 {
        let expanded = cursor_diagnostics(f, vp, opts.diagnostic_view, vp.cache.row, clock_ns(),
                                          opts.diagnostic_pause || mode == editor::Mode.Insert, opts.diagnostic_report);
        // Cursor columns run through the blank status row. Keep that
        // underlay for the statusline's own styles on cache hits, too.
        let bounds = if focused && opts.cursorcolumn { a } else { clip_bottom(a, 1) };
        var key = render_key(f, bounds, vp, index, size, focused, expanded, opts);
        var state: u8[>..] = [];
        let eligible = render_inputs(f, key, ranges, path, mode, state);
        let selection_start = state.len;
        var columns: u8[>..] = [];
        if focused && opts.cursorcolumn && !opts.soft_wrap && ranges.len > 128 && opts.revision >= 0 &&
           f.inlays.len == 0 && f.colors.len == 0 {
            prepare_columns(f.columns, columns, text, ranges, index, vp.left, vp.width, opts);
        }
        let keep = eligible && render_selections(key, text, ranges, state, columns);
        if keep && !resized && replay_pane(f, key, state) {
            f.color_swatches = opts.color_swatches;
            f.color_values = opts.color_values;
            if !has_annotations(vp, opts) {
                if f.diagnostics.len > 0 || f.inlays.len > 0 || f.colors.len > 0 {
                    decorate_colors(f, size, opts);
                    prepare_annotations(f, wraps(vp.width, opts));
                }
                bind_annotations(f, vp, opts, cursor, expanded);
            } else { touch_annotations(vp, cursor, expanded); }
        } else {
            let origin = f.glyphs.len;
            decorate_colors(f, size, opts);
            prepare_annotations(f, wraps(vp.width, opts));
            bind_annotations(f, vp, opts, cursor, expanded);
            var rows: VisualLine[>..] = [];
            let first = visible_rows(rows, text, vp, opts, cursor, vp.cache.row, lines, f.inlays, resized);
            if first < rows.len {
                let past = min(rows.len, first + body.height + max(0, vp.virtual_offset));
                let last = rows[past-1];
                // A wrap inside a swatch can push the source grapheme
                // onto the next row. Retain its inherited style.
                let trailing = last.hint_end > 0 && f.inlays[last.hint_end-1].pos == last.end;
                let end = last.end + (if trailing { 1 } else { 0 });
                visible_overlays(f, focused, size, rows[first].start, end);
                highlight_rows(f, path, text, rows[first..past], vp, opts);
            }
            let ctx = ViewContext {
                body: body, gutter: vp.gutter, left: vp.left, cursor: cursor,
                current_row: vp.cache.row, current_col: vp.cache.visual_column,
                matching: if focused { document_match(f, path, text, cursor, opts) } else { -1 },
                focused: focused, primary: index, insert: mode == editor::Mode.Insert,
                paint: document_paint(f, opts, mode),
                virtual_offset: if has_annotations(vp, opts) || vp.virtual_offset > 0 { vp.virtual_offset } else { -1 },
                ..
            };
            if columns.len > 0 && key.left != vp.left {
                prepare_columns(f.columns, columns, text, ranges, index, vp.left, vp.width, opts);
            }
            draw_document(f, text, ranges, rows[first..], ctx, opts, expanded, columns);
            diagnostic_panel(f, body, cursor, opts.diagnostics);
            if focused && f.cursor_target.rgb >= 0 {
                f.cursor_target.source = cursor;
                f.cursor_target.offset = CursorOffset {
                    top: vp.top, left: vp.left, part: vp.wrap_offset, virtual_offset: vp.virtual_offset
                };
            }
            if keep && !ts::frame.pending {
                let moved = key.top != vp.top || key.virtual_offset != vp.virtual_offset || key.left != vp.left;
                key.top = vp.top;
                key.left = vp.left;
                key.part = vp.wrap_offset;
                key.virtual_offset = vp.virtual_offset;
                // Follow-cursor can move the viewport during layout.
                // Store the selections for the actual painted interval.
                if moved { state.pop_n(state.len-selection_start); }
                if !moved || render_selections(key, text, ranges, state, columns) { save_pane(f, key, state, origin); }
            }
        }
    }
    right_border(f, a);
    let first = if ranges.len > 0 { clamp(hx::lo(ranges[index]), 0, text.len) } else { 0 };
    let past = if ranges.len > 0 { clamp(hx::hi(ranges[index]), 0, text.len) } else { 0 };
    // A pane without any height still has a statusline, over its neighbors.
    statusline(f, vp.cache.selection, rect(a.x, max(a.y, bottom(a)-1), a.width, 1), path, mode, modified,
        focused, vp.cache.row, vp.cache.raw_column, ranges.len, index, opts, lines, text, absolute_path, first, past);
    clear_decorations(f);
}
