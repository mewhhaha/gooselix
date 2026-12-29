// Port of helix-tui/src/terminal.rs. Diff by glyph content, never by byte
// arena offsets. Unchanged frames including the cursor produce no output.
namespace tui;
import os;
import tui.backend.kitty;
import term.ui.cursor_graphics;
import tui.buffer;
import tui.backend.termina;

fn invalidate(f: Frame&) { f.force_clear = true; clear_cache(f.native_cache); }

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

fn end_frame(f: Frame&, out: u8[>..]&) {
    let full = f.force_clear || f.previous.len != f.cells.len;
    let now = clock_ns();
    let changed = observe(f.graphics,f.cursor_target,now);
    let refresh = changed || (full && f.graphics.target.rgb >= 0) ||
                  (f.graphics.next_tick >= 0 && f.graphics.next_tick <= now);
    var started = false;
    var next_x = -1;
    var next_y = -1;
    var last = Style {};
    for index in f.cells.len {
        let cell = f.cells[index];
        if cell.width == 0 || (!full && same_cell(f, index)) { continue; }
        if !started {
            out.append("\x1b[?2026h\x1b[?25l");
            if full { out.append("\x1b[0m\x1b[2J"); }
            started = true;
        }
        let x = index % f.bounds.width;
        let y = index / f.bounds.width;
        if x != next_x || y != next_y { ansi_position(out, x, y); }
        if next_x == -1 || cell.style != last { ansi_style(out, cell.style); last = cell.style; }
        append_glyph(out, cell, f.glyphs);
        next_x = x + cell.width;
        next_y = y;
    }
    if !started && !full && !refresh && f.cursor == f.presented { return; }
    if !started { out.append("\x1b[?2026h\x1b[?25l"); }
    out.append("\x1b[0m");
    if inside(f.bounds, f.cursor.x, f.cursor.y) {
        ansi_position(out, f.cursor.x, f.cursor.y);
        if f.cursor.kind != NO_CURSOR { format(out, "\x1b[", f.cursor.kind, " q\x1b[?25h"); }
    }
    if refresh { kitty::draw(f.graphics,out,now); }
    out.append("\x1b[?2026l");
    f.presented = f.cursor;
    f.force_clear = false;
    if started || full {
        f.previous.clear();
        f.previous.append(f.cells);
        f.prev_glyphs.clear();
        f.prev_glyphs.append(f.glyphs);
    }
}
