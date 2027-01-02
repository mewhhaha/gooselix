// ANSI backend for helix-tui/src/backend/termina.rs. The surrounding host
// manages raw mode, polling, terminal size and output writes.
namespace tui;
import std;
import view.graphics;
import tui.backend.protocol;

fn mouse_capture(out: u8[>..]&, enable: bool) {
    protocol.mouse_active = enable;
    if enable { out.append("\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1015h\x1b[?1006h"); }
    else { out.append("\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1015l\x1b[?1006l"); }
}

fn enter(out: u8[>..]&, mouse: bool, keyboard: KeyboardProtocol = KeyboardProtocol.Auto) {
    // Alternate screen, bracketed paste, focus reporting.
    out.append("\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1004h\x1b[2J\x1b[H");
    probe_terminal(out, keyboard);
    if mouse { mouse_capture(out, true); }
}

fn leave(out: u8[>..]&) {
    if protocol.synchronized_output { out.append("\x1b[?2026l"); }
    if protocol.mouse_active { mouse_capture(out, false); }
    restore_protocol(out);
    out.append("\x1b[?1004l\x1b[?2004l\x1b[0m\x1b[0 q\x1b[?25h\x1b[?1049l");
}

fn ansi_position(out: u8[>..]&, x: i64, y: i64) {
    format(out, "\x1b[", y + 1, ";", x + 1, "H");
}

// Approximate isolated RGB styles (e.g. color swatches) on indexed
// terminals, choosing the closer of the 6x6x6 cube and the grayscale ramp.
fn color_level(c: i64) -> i64 {
    if c < 48 { return 0; }
    if c < 115 { return 1; }
    (c-35) / 40
}

fn nearest_index(c: i64) -> i64 {
    let levels: i64[6] = [0, 95, 135, 175, 215, 255];
    let channels: i64[3] = [(c >> 16) & 255, (c >> 8) & 255, c & 255];
    let gray = clamp(((channels[0]+channels[1]+channels[2])/3 - 3)/10, 0, 23);
    var cube = 0;
    var cube_dist = 0;
    var gray_dist = 0;
    for ch in channels {
        let level = color_level(ch);
        let diff = ch-levels[level];
        let neutral = ch-(gray*10+8);
        cube = cube*6+level;
        cube_dist += diff*diff;
        gray_dist += neutral*neutral;
    }
    if gray_dist < cube_dist { 232 + gray } else { 16 + cube }
}

// helix-tui/backend/termina.rs::draw. Keep the current SGR attributes
// through positioning commands and emit only changes between cells.
fn ansi_color(out: u8[>..]&, component: i64, color: i64) {
    if color < 0 { format(out, component+1); return; }
    if color >= INDEXED || !true_color() {
        let index = if color >= INDEXED { color - INDEXED } else { nearest_index(color) };
        if component == 58 { format(out, "58:5:", index); }
        else if index < 8 { format(out, component-8+index); }
        else if index < 16 { format(out, component+44+index); }
        else { format(out, component, ";5;", index); }
    } else if component == 58 {
        format(out, "58:2::", (color >> 16) & 255, ":", (color >> 8) & 255, ":", color & 255);
    } else {
        format(out, component, ";2;", (color >> 16) & 255, ";", (color >> 8) & 255, ";", color & 255);
    }
}

fn sgr(out: u8[>..]&, start: i64, code: const u8[:] = "") {
    if out.len == start { out.append("\x1b["); }
    else { out.push(';'); }
    if code.len > 0 { out.append(code); }
}

fn diff_modifiers(out: u8[>..]&, start: i64, before: i64, after: i64) {
    let removed = before & ~after;
    var added = after & ~before;
    // Intensity and blink have shared reset codes. Like Helix, set only dim
    // again after a reset. Bold text loses its weight behind a dim cell.
    if (removed & (BOLD | DIM)) != 0 { sgr(out, start, "22"); }
    if (removed & BOLD) != 0 { added |= after & DIM; }
    if (removed & ITALIC) != 0 { sgr(out, start, "23"); }
    if (removed & (SLOW_BLINK | RAPID_BLINK)) != 0 { sgr(out, start, "25"); }
    if (removed & REVERSED) != 0 { sgr(out, start, "27"); }
    if (removed & HIDDEN) != 0 { sgr(out, start, "28"); }
    if (removed & CROSSED_OUT) != 0 { sgr(out, start, "29"); }
    if (added & BOLD) != 0 { sgr(out, start, "1"); }
    if (added & DIM) != 0 { sgr(out, start, "2"); }
    if (added & ITALIC) != 0 { sgr(out, start, "3"); }
    if (added & SLOW_BLINK) != 0 { sgr(out, start, "5"); }
    if (added & RAPID_BLINK) != 0 { sgr(out, start, "6"); }
    if (added & REVERSED) != 0 { sgr(out, start, "7"); }
    if (added & HIDDEN) != 0 { sgr(out, start, "8"); }
    if (added & CROSSED_OUT) != 0 { sgr(out, start, "9"); }
}

fn ansi_style(out: u8[>..]&, style: Style, previous: Style = Style {}) {
    // Terminals vary in how they parse colon parameters mixed with other
    // SGRs. Match the separate color and underline commands from Termina.
    let extended = extended_underlines();
    if extended && max(RESET, style.underline_color) != max(RESET, previous.underline_color) {
        out.append("\x1b[");
        ansi_color(out, 58, style.underline_color);
        out.push('m');
    }
    let limit: i32 = if extended { 5 } else { 1 };
    let underline = clamp(style.underline, 0, limit);
    if underline != clamp(previous.underline, 0, limit) {
        if underline == 0 { out.append("\x1b[24m"); }
        else if underline == 1 { out.append("\x1b[4m"); }
        else if underline == 2 { out.append("\x1b[21m"); }
        else { format(out, "\x1b[4:", underline, "m"); }
    }
    let start = out.len;
    if previous.add != style.add { diff_modifiers(out, start, previous.add, style.add); }
    if max(RESET, style.fg) != max(RESET, previous.fg) {
        sgr(out, start);
        ansi_color(out, 38, style.fg);
    }
    if max(RESET, style.bg) != max(RESET, previous.bg) {
        sgr(out, start);
        ansi_color(out, 48, style.bg);
    }
    if out.len != start { out.push('m'); }
}
