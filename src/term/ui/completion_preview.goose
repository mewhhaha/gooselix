// Port of helix-term/src/ui/completion.rs::PromptEvent::Update.
// Temporary changes are applied to a render-only snapshot. The editor,
// language server, history and committed viewport keep the old revision.
namespace tui;
import std;
import core.transaction;
import core.line_ending;
import core.syntax.transport;
import lsp.result;
import term.ui.editor;

fn preview_map(changes: const PreviewEdit[:], pos: i64, inverse: bool,
               line: bool = false, after: bool = false) -> i64 {
    var low = 0;
    var high = changes.len;
    while low < high {
        let half = (low+high)/2;
        let c = changes[half];
        let first = if line { c.row } else if inverse { c.from } else { c.start };
        if first > pos { high = half; } else { low = half+1; }
    }
    if low == 0 { return pos; }
    let c = changes[low-1];
    if line {
        if pos <= c.last { return c.shifted; }
        return pos + c.final_row-c.last;
    }
    if inverse {
        if pos < c.past { return c.start; }
        return pos + c.end-c.past;
    }
    if pos < c.end { return if after { c.past } else { c.from }; }
    if pos == c.start && !after { return c.from; }
    pos + c.past-c.end
}

// The row of the original text below which a previewed row is drawn.
fn preview_row_source(changes: const PreviewEdit[:], row: i64) -> i64 {
    var source = row;
    for c in changes {
        if c.shifted > row { break; }
        source = if row > c.final_row { row-c.final_row+c.last } else { min(c.row+row-c.shifted, c.last) };
    }
    source
}

fn color_touched(changes: const PreviewEdit[:], color: ColorSample) -> bool {
    for c in changes {
        if c.start == c.end {
            if color.start <= c.start && c.start <= color.end { return true; }
        } else if c.start < color.end && color.start < c.end { return true; }
    }
    false
}

fn preview_decorations(f: Frame&, changes: const PreviewEdit[:]) {
    for &d in f.diagnostics {
        d.line = preview_map(changes, d.line, false, true);
        d.start = preview_map(changes, d.start, false);
        d.end = preview_map(changes, d.end, false, false, true);
    }
    for &h in f.highlights {
        h.start = preview_map(changes, h.start, false);
        h.end = preview_map(changes, h.end, false, false, true);
    }
    // update_color_annotations drops the swatches that an edit touches.
    var kept = 0;
    for &c in f.colors {
        if color_touched(changes, c) { continue; }
        c.start = preview_map(changes, c.start, false);
        c.end = preview_map(changes, c.end, false, false, true);
        f.colors[kept] = c;
        kept += 1;
    }
    f.colors.pop_n(f.colors.len-kept);
    for &h in f.hunks {
        h.first = preview_map(changes, h.first, false, true);
        h.past = preview_map(changes, h.past, false, true);
    }
    for &b in f.breakpoints { b.line = preview_map(changes, b.line, false, true); }
    for &hint in f.inlays { hint.pos = preview_map(changes, hint.pos, false, false, true); }
}

fn preview_boundary(text: const u8[:], at: i64) -> bool {
    at >= 0 && at <= text.len && (at == text.len || (text[at] & 0xc0) != 0x80)
}

// Build the old-to-new coordinate map once. The active document still
// owns the line index, so a change near EOF need not scan its prefix.
fn preview_changes(text: const u8[:], revision: i64, transaction: const hx::Transaction&,
                   changes: PreviewEdit[>..]&) -> i64 {
    let indexed = hx::lines_indexed(text.len, revision);
    var before = 0;
    var row = 0;
    var bytes = 0;
    var shift = 0;
    for op in transaction.edits {
        if indexed && op.start-before > 4096 { row = hx::line_number(text, op.start, revision); }
        else { row += hx::line_count(text[before..op.start])-1; }
        let last = if indexed && op.end-op.start > 4096 { hx::line_number(text, op.end, revision) }
                   else { row+hx::line_count(text[op.start..op.end])-1 };
        let new_rows = hx::line_count(transaction.data[op.a..op.b])-1;
        let from = op.start+bytes;
        bytes += op.b-op.a-(op.end-op.start);
        changes.push(PreviewEdit { start: op.start, end: op.end, from: from, past: op.end+bytes,
                     row: row, last: last, shifted: row+shift, final_row: row+shift+new_rows });
        before = op.end;
        shift += new_rows-(last-row);
        row = last;
    }
    shift
}

// Keep the already materialized prefix while browsing alternatives at
// the same revision. For equal-size edits the intervening document bytes
// never move, so compare and overwrite only the small replacement slices.
fn patch_preview(f: Frame&, text: const u8[:], transaction: const hx::Transaction&,
                 changes: const PreviewEdit[:], reuse: bool) -> bool {
    let displayed .= f.provisional_text;
    let old = f.provisional_edits[..];
    var same = reuse && old.len == changes.len;
    if same {
        for edit, i in changes {
            if old[i].start != edit.start || old[i].end != edit.end || old[i].past != edit.past {
                same = false;
                break;
            }
        }
    }
    if same {
        var unchanged = true;
        for op, i in transaction.edits {
            let edit = changes[i];
            let value = transaction.data[op.a..op.b];
            if displayed[edit.from..edit.past] != value {
                displayed[edit.from..edit.past].move_from(value);
                unchanged = false;
            }
        }
        return unchanged;
    }
    var before = if reuse { min(old[0].start, changes[0].start) } else { 0 };
    displayed.pop_n(displayed.len-before);
    for op in transaction.edits {
        displayed.append(text[before..op.start]);
        displayed.append(transaction.data[op.a..op.b]);
        before = op.end;
    }
    displayed.append(text[before..]);
    false
}

// Seed the transient line cache with a known byte and row near the primary
// cursor. Keep lexer state only up to the first changed source byte.
fn preview_cache(source: LineCache, prefix: i64, change: PreviewEdit,
                 revision: i64, size: i64, lines: i64) -> LineCache {
    var cache = LineCache { revision: revision, size: size, lines: lines,
                            row: change.shifted, start: -1, end: -1, cursor: change.from, .. };
    if source.revision >= 0 && source.syntax_start <= prefix {
        cache.syntax_generation = source.syntax_generation;
        cache.syntax_start = source.syntax_start;
        cache.syntax_language = source.syntax_language;
        cache.syntax_state = source.syntax_state;
    }
    cache
}

// Every pane of the document shows the preview. Only the focused one lets
// it scroll the view and takes the mouse.
fn draw_completion_view(f: Frame&, pane: Rect, vp: Viewport&, text: const u8[:],
                         ranges: const hx::Range[:], primary: i64, path: const u8[:],
                         mode: editor::Mode, modified: bool, focused: bool, opts: const Options&,
                         edits: const svc::Edit[:], replacement: const u8[:],
                         selections: const hx::Range[:] = [], selected: i64 = -1,
                         absolute_path: const u8[:] = "") {
    var transaction = hx::Transaction {};
    var prev = 0;
    for op in edits {
        if op.start < prev || op.end < op.start || op.b < op.a ||
           !preview_boundary(text, op.start) || !preview_boundary(text, op.end) ||
           !preview_boundary(replacement, op.a) || !preview_boundary(replacement, op.b) {
            hx::reset(transaction);
            break;
        }
        hx::change(transaction, op.start, op.end, replacement[op.a..op.b]);
        prev = op.end;
    }
    if transaction.edits.len == 0 {
        draw_view(f, pane, vp, text, ranges, primary, path, mode, modified, focused, opts, absolute_path);
        return;
    }
    var changes: PreviewEdit[>..] = [];
    let shift = preview_changes(text, opts.revision, transaction, changes);
    let reuse = opts.revision >= 0 && f.provisional_revision == opts.revision && f.provisional_edits.len > 0;
    if f.provisional_revision != opts.revision { f.provisional_mouse = false; }
    f.provisional_revision = opts.revision;
    if !patch_preview(f, text, transaction, changes, reuse) {
        f.provisional_snapshot = next_preview_revision();
        f.provisional_edits.clear();
        f.provisional_edits.append(changes);
        // Until its own colors arrive, the preview shows those of the text.
        let last = changes[changes.len-1];
        ts::advance_document(opts.revision, f.provisional_snapshot, text.len, f.provisional_text.len,
                        changes[0].start, text.len-last.end);
    }
    let displayed .= f.provisional_text;
    var active = primary;
    var mapped: hx::Range[>..] = [];
    if selections.len > 0 {
        mapped.append(selections);
        active = clamp(selected, 0, mapped.len-1);
        let forward = primary < 0 || primary >= ranges.len || ranges[primary].anchor <= ranges[primary].head;
        for &r in mapped { r = hx::with_direction(r, forward); }
    } else {
        mapped.append(ranges);
        hx::map_ranges(text, transaction, mapped[..]);
    }
    hx::ensure_invariants(displayed, mapped, active);
    preview_decorations(f, changes);
    var transient = vp;
    transient.top = preview_map(changes, vp.top, false, true);
    var options = opts;
    options.revision = f.provisional_snapshot;
    options.cursor_smear = false;
    if focused && f.provisional_mouse && f.provisional_ranges.len > 0 {
        transient = f.provisional_view;
        mapped.clear();
        mapped.append(f.provisional_ranges);
        active = f.provisional_primary;
        hx::ensure_invariants(displayed, mapped, active);
    } else if focused {
        f.provisional_mouse = false;
        f.provisional_ranges.clear();
        f.provisional_ranges.append(mapped);
        f.provisional_primary = active;
    }
    if focused && f.provisional_view.cache.revision == options.revision {
        transient.cache = f.provisional_view.cache;
    } else {
        let source = if opts.revision >= 0 && vp.cache.revision == opts.revision && vp.cache.size == text.len {
            vp.cache
        } else { LineCache { lines: hx::line_count(text, opts.revision), .. } };
        let change = changes[clamp(primary, 0, changes.len-1)];
        transient.cache = preview_cache(source, changes[0].start, change, options.revision, displayed.len, source.lines+shift);
    }
    ts::bind_completion(options.revision, opts.revision);
    draw_view(f, pane, transient, displayed, mapped, active, path, mode, modified, focused, options, absolute_path);
    if focused { keep_preview(f, vp, transient, changes); }
    else { vp.refresh = transient.refresh; }
    // Hit testing, labels and any callbacks still address the real buffer.
    let a = intersection(f.bounds, clip_bottom(pane, 1));
    for y in a.y..bottom(a) {
        let line = y*f.bounds.width;
        for &cell in f.cells[line+a.x..line+right(a)] {
            if cell.source >= 0 { cell.source = preview_map(changes, cell.source, true) as i32; }
            else if cell.source < -1 {
                cell.source = virtual_source(preview_map(changes, source_offset(cell.source), true));
            }
        }
    }
}

fn keep_preview(f: Frame&, vp: Viewport&, transient: Viewport, changes: const PreviewEdit[:]) {
    // The savepoint restores text and selection but not the view. What a
    // suggestion or the mouse scrolled stays until the cursor needs a move.
    vp.left = transient.left;
    vp.top = preview_row_source(changes, transient.top);
    vp.wrap_offset = transient.wrap_offset;
    vp.virtual_offset = transient.virtual_offset;
    f.provisional = true;
    f.provisional_view = transient;
}
