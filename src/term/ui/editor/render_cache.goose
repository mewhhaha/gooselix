// Port of helix-term/src/ui/editor/render_cache.rs. Keep at most eight
// panes / 8 MiB of cells, annotations and glyphs. No cell points into a
// previous frame's arena. Statuslines and separators are always painted.
namespace tui;
import std;
import core.selection;
import core.line_ending;
import core.syntax.transport;
import term.ui.text_decorations;
import term.ui.text_decorations.diagnostics;
import tui.buffer;

let MAX_RENDER_BYTES: i64 = 8*1024*1024;
let MAX_RENDER_ENTRIES: i64 = 8;

fn render_cell_bytes(bounds: Rect) -> i64 {
    let exemplar = [Cell {}];
    area(bounds)*bytes_of(exemplar).len
}

fn render_key(f: const Frame&, bounds: Rect, vp: const Viewport&, primary: i64,
              size: i64, focused: bool, expanded: bool, opts: const Options&) -> RenderKey {
    var options = opts;
    // Statusline-only values can change while the body stays stationary.
    options.register = 0;
    options.branch.clear();
    options.spinner_ms = -1;
    options.workspace_diagnostics = [0;4];
    options.diagnostic_report = 0;
    options.status = StatusConfig {};
    if !opts.cursor_smear { options.cursor_identity = 0; }
    RenderKey { bounds: bounds, top: vp.top, left: vp.left, part: vp.wrap_offset, virtual_offset: vp.virtual_offset,
                gutter: vp.gutter, primary: primary, size: size, generation: ts::generation,
                focused: focused, terminal_focused: f.terminal_focused,
                expanded: expanded && f.diagnostics.len > 0, options: options }
}

// The ABI here supplies values instead of Arc identities and generation
// counters for annotations. Save their exact packed contents with lengths
// so edits, reordering and replacement all invalidate the same way.
fn render_inputs(f: const Frame&, key: const RenderKey&, ranges: const hx::Range[:],
                 path: const u8[:], mode: editor::Mode, state: u8[>..]&) -> bool {
    if key.options.revision < 0 || key.options.diagnostic_view < 0 || f.breakpoints.len > 0 {
        return false;
    }
    let counts = [ranges.len, path.len, f.diagnostics.len, f.highlights.len,
                  f.inlays.len, f.colors.len, f.hunks.len, f.labels.len];
    let bytes = bytes_of(counts).len+path.len+1+
                bytes_of(f.diagnostics).len+bytes_of(f.highlights).len+bytes_of(f.inlays).len+
                bytes_of(f.colors).len+bytes_of(f.hunks).len+f.labels.len;
    if bytes + render_cell_bytes(key.bounds) > MAX_RENDER_BYTES { return false; }
    state.append(bytes_of(counts));
    state.append(path);
    state.append(bytes_of([mode]));
    state.append(bytes_of(f.diagnostics));
    state.append(bytes_of(f.highlights));
    state.append(bytes_of(f.inlays));
    state.append(bytes_of(f.colors));
    state.append(bytes_of(f.hunks));
    state.append(f.labels);
    true
}

// One physical line per screen row bounds the source interval, including
// wrapping and virtual lines. Keep the primary independently because it
// can scroll into view even when both endpoints are outside. Visible
// cursor columns depend on offscreen selections too. Preserve either
// their exact column mask or, if unavailable, the full selection list.
fn render_selections(key: const RenderKey&, text: const u8[:], ranges: const hx::Range[:],
                     state: u8[>..]&, columns: const u8[:]) -> bool {
    var first = 0;
    var past = ranges.len;
    let opts .= key.options;
    let narrowed = ranges.len > 128 && (!key.focused || !opts.cursorcolumn || columns.len > 0) &&
                   hx::lines_indexed(text.len, opts.revision);
    if narrowed {
        let start = hx::line_pos(text, key.top, opts.revision);
        let end = hx::line_pos(text, key.top+key.bounds.height+max(key.virtual_offset, 0), opts.revision);
        first, past = visible_selection_indices(ranges, start, end, text.len);
    }
    let indices = [first, past, if narrowed { 1 } else { 0 }];
    state.append(bytes_of(indices));
    if narrowed {
        state.append(bytes_of(ranges[key.primary..key.primary+1]));
        state.append(columns);
    }
    let selected = bytes_of(ranges[first..past]);
    if state.len + selected.len + render_cell_bytes(key.bounds) > MAX_RENDER_BYTES {
        return false;
    }
    state.append(selected);
    true
}

fn replay_pane(f: Frame&, key: const RenderKey&, state: const u8[:]) -> bool {
    for &entry in f.render_entries {
        if entry.key.options.diagnostic_view != key.options.diagnostic_view ||
           entry.key != key || f.render_bytes[entry.start..entry.split] != state {
            continue;
        }
        f.render_clock += 1;
        f.render_hits += 1;
        entry.used = f.render_clock;
        let delta = (f.glyphs.len-entry.origin) as i32;
        f.glyphs.append(f.render_bytes[entry.split..entry.end]);
        let a = key.bounds;
        var source = entry.cells;
        for y in a.y..bottom(a) {
            let at = y*f.bounds.width+a.x;
            f.cells[at..at+a.width].move_from(f.render_cells[source..source+a.width]);
            if delta != 0 && entry.end != entry.split {
                for &cell in f.cells[at..at+a.width] {
                    if cell.size > 0 { cell.glyph += delta; }
                }
            }
            source += a.width;
        }
        if key.focused {
            f.cursor = entry.cursor;
            f.cursor_target = entry.target;
        }
        if entry.wake { wake_diagnostics(f); }
        if entry.overlapped { f.overlapped = true; }
        return true;
    }
    false
}

fn drop_pane(f: Frame&, slot: i64) {
    let c = f.render_entries[slot].cells;
    let n = area(f.render_entries[slot].key.bounds);
    let at = f.render_entries[slot].start;
    let size = f.render_entries[slot].end-at;
    let last = f.render_entries.len-1;
    if slot < last { f.render_entries[slot] = f.render_entries[last]; }
    f.render_entries.pop_n(1);
    f.render_cells[c..f.render_cells.len-n].move_from(f.render_cells[c+n..]);
    f.render_cells.pop_n(n);
    f.render_bytes[at..f.render_bytes.len-size].move_from(f.render_bytes[at+size..]);
    f.render_bytes.pop_n(size);
    for &entry in f.render_entries {
        if entry.cells > c { entry.cells -= n; }
        if entry.start > at {
            entry.start -= size;
            entry.split -= size;
            entry.end -= size;
        }
    }
}

fn save_pane(f: Frame&, key: const RenderKey&, state: const u8[:], origin: i64) {
    let a = key.bounds;
    let size = state.len+f.glyphs.len-origin;
    let count = area(a);
    let bytes = size+render_cell_bytes(a);
    if bytes > MAX_RENDER_BYTES { return; }
    // Same geometry, equally long payload: overwrite in place. In
    // particular, a moving active pane never shifts its static neighbors.
    var slot = -1;
    var replace = -1;
    for &entry, i in f.render_entries {
        if entry.key.options.diagnostic_view == key.options.diagnostic_view {
            if area(entry.key.bounds) == count && entry.end-entry.start == size { slot = i; }
            else { replace = i; }
            break;
        }
    }
    if replace >= 0 { drop_pane(f, replace); }
    if slot < 0 {
        while f.render_entries.len >= MAX_RENDER_ENTRIES ||
              bytes_of(f.render_cells).len+f.render_bytes.len+bytes > MAX_RENDER_BYTES {
            var oldest = 0;
            for &entry, i in f.render_entries {
                if entry.used < f.render_entries[oldest].used { oldest = i; }
            }
            drop_pane(f, oldest);
        }
    }
    let c = if slot < 0 { f.render_cells.len } else { f.render_entries[slot].cells };
    let start = if slot < 0 { f.render_bytes.len } else { f.render_entries[slot].start };
    let split = start+state.len;
    f.render_clock += 1;
    let entry = RenderEntry {
        key: key, used: f.render_clock, cells: c, start: start, split: split,
        end: start+size, origin: origin, cursor: f.cursor, target: f.cursor_target,
        wake: f.diagnostic_wake, overlapped: f.overlapped
    };
    if slot < 0 {
        f.render_entries.push(entry);
        f.render_bytes.append(state);
        f.render_bytes.append(f.glyphs[origin..]);
    } else {
        f.render_entries[slot] = entry;
        f.render_bytes[start..split].move_from(state);
        f.render_bytes[split..start+size].move_from(f.glyphs[origin..]);
    }
    var dst = c;
    for y in a.y..bottom(a) {
        let at = y*f.bounds.width+a.x;
        if slot < 0 { f.render_cells.append(f.cells[at..at+a.width]); }
        else { f.render_cells[dst..dst+a.width].move_from(f.cells[at..at+a.width]); }
        dst += a.width;
    }
}
