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

fn enter(out: u8[>..]&, mouse: bool, keyboard: i64 = 0) {
    // Alternate screen, no autowrap, bracketed paste, focus reporting.
    out.append("\x1b[?1049h\x1b[?25l\x1b[?7l\x1b[?2004h\x1b[?1004h\x1b[2J\x1b[H");
    probe_terminal(out,keyboard);
    if mouse { mouse_capture(out,true); }
}

fn leave(out: u8[>..]&) {
    if protocol.synchronized_output { out.append("\x1b[?2026l"); }
    if protocol.mouse_active { mouse_capture(out,false); }
    restore_protocol(out);
    out.append("\x1b[?1004l\x1b[?2004l\x1b[?7h\x1b[0m\x1b[0 q\x1b[?25h\x1b[?1049l");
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
    let levels: i64[6] = [0,95,135,175,215,255];
    let channels: i64[3] = [(c >> 16) & 255,(c >> 8) & 255,c & 255];
    let gray = clamp(((channels[0]+channels[1]+channels[2])/3 - 3)/10,0,23);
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

fn ansi_color(out: u8[>..]&, component: i64, color: i64) {
    if color < 0 { return; }
    if color >= INDEXED || !true_color() {
        let index = if color >= INDEXED { color - INDEXED } else { nearest_index(color) };
        if component == 58 { format(out,";58:5:",index); }
        else if index < 8 { format(out,";",component-8+index); }
        else if index < 16 { format(out,";",component+44+index); }
        else { format(out, ";", component, ";5;", index); }
    } else if component == 58 {
        format(out,";58:2::",(color >> 16) & 255,":",(color >> 8) & 255,":",color & 255);
    } else {
        format(out, ";", component, ";2;", (color >> 16) & 255,
            ";", (color >> 8) & 255, ";", color & 255);
    }
}

fn ansi_style(out: u8[>..]&, style: Style) {
    out.append("\x1b[0");
    if (style.add & BOLD) != 0 { out.append(";1"); }
    if (style.add & DIM) != 0 { out.append(";2"); }
    if (style.add & ITALIC) != 0 { out.append(";3"); }
    if style.underline == 1 || (style.underline > 1 && !extended_underlines()) { out.append(";4"); }
    else if style.underline > 1 { format(out, ";4:", style.underline); }
    if (style.add & SLOW_BLINK) != 0 { out.append(";5"); }
    if (style.add & RAPID_BLINK) != 0 { out.append(";6"); }
    if (style.add & REVERSED) != 0 { out.append(";7"); }
    if (style.add & HIDDEN) != 0 { out.append(";8"); }
    if (style.add & CROSSED_OUT) != 0 { out.append(";9"); }
    ansi_color(out, 38, style.fg);
    ansi_color(out, 48, style.bg);
    if extended_underlines() { ansi_color(out, 58, style.underline_color); }
    out.push('m');
}
