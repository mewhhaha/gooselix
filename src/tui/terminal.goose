// Port of helix-tui/src/terminal.rs. Diff by glyph content, never by byte
// arena offsets. Unchanged frames including the cursor produce no output.
namespace tui;
import os;
import tui.backend.kitty;
import term.ui.cursor_graphics;
import tui.buffer;
import tui.backend.termina;
import tui.backend.protocol;

fn invalidate(f: Frame&) {
    f.force_clear = true;
    f.theme.name.clear();
    clear_cache(f.native_cache);
}

fn animation_timeout(f: const Frame&) -> i64 {
    if f.graphics.next_tick < 0 { return -1; }
    let remaining = f.graphics.next_tick-clock_ns();
    return max(0,(remaining+999999)/1000000);
}

fn animate_at(f: Frame&, out: u8[>..]&, now: i64) {
    if f.graphics.next_tick >= 0 && f.graphics.next_tick <= now {
        kitty::draw(f.graphics,out,now);
    }
}

fn animate(f: Frame&, out: u8[>..]&) { animate_at(f,out,clock_ns()); }

fn clear_graphics(f: Frame&, out: u8[>..]&) {
    kitty::clear(f.graphics,out);
    f.cursor_target = CursorTarget {};
}

fn start_update(out: u8[>..]&) {
    if protocol.synchronized_output { out.append("\x1b[?2026h"); }
    out.append("\x1b[?25l");
}

fn end_frame(f: Frame&, out: u8[>..]&) {
    update_protocol(out,f.background.bg);
    let full = f.force_clear || f.previous.len != f.cells.len;
    let now = clock_ns();
    let changed = observe(f.graphics,f.cursor_target,now);
    let refresh = changed || (full && f.graphics.target.rgb >= 0) ||
                  (f.graphics.next_tick >= 0 && f.graphics.next_tick <= now);
    var started = false;
    var next_x = -1;
    var next_y = -1;
    var last = Style {};
    // Equal packed row cells imply equal text only when the glyph arenas
    // match too. Fall back to the glyph-aware diff for all other rows.
    let same_glyphs = !full && f.glyphs == f.prev_glyphs;
    for row in f.bounds.height {
        let begin = row*f.bounds.width;
        let past = begin+f.bounds.width;
        if same_glyphs && bytes_of(f.cells[begin..past]) == bytes_of(f.previous[begin..past]) { continue; }
        for index in begin..past {
            let cell .= f.cells[index];
            if cell.width == 0 || (!full && same_cell(f, index)) { continue; }
            if !started {
                start_update(out);
                if full { out.append("\x1b[0m\x1b[2J"); }
                started = true;
            }
            let x = index % f.bounds.width;
            let y = index / f.bounds.width;
            if x != next_x || y != next_y { ansi_position(out, x, y); }
            if next_x == -1 || cell.style != last { ansi_style(out,cell.style,last); last = cell.style; }
            append_glyph(out, cell, f.glyphs);
            // Termina assumes adjacency only for consecutive cell
            // coordinates. Reposition after wide glyphs because terminal
            // Unicode width tables can disagree with the editor's.
            next_x = x + 1;
            next_y = y;
            // Buffer::diff skips the first continuation cell and draws
            // any remaining padding. Clear stale text when a cluster
            // measured as four or more cells renders as a single emoji.
            if cell.width > 2 {
                ansi_position(out,x+2,y);
                ansi_style(out,Style {},last);
                last = Style {};
                for _ in 2..cell.width { out.push(' '); }
                next_x = x+cell.width;
            }
        }
    }
    if !started && !full && !refresh && f.cursor == f.presented { return; }
    if !started { start_update(out); }
    out.append("\x1b[0m");
    if inside(f.bounds, f.cursor.x, f.cursor.y) {
        ansi_position(out, f.cursor.x, f.cursor.y);
        if f.cursor.kind != NO_CURSOR { format(out, "\x1b[", f.cursor.kind, " q\x1b[?25h"); }
    }
    if refresh { kitty::draw(f.graphics,out,now); }
    if protocol.synchronized_output { out.append("\x1b[?2026l"); }
    f.presented = f.cursor;
    f.force_clear = false;
    if started || full {
        f.previous.clear();
        f.previous.append(f.cells);
        f.prev_glyphs.clear();
        f.prev_glyphs.append(f.glyphs);
    }
}
