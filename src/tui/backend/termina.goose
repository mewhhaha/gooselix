// ANSI backend for helix-tui/src/backend/termina.rs. The surrounding host
// manages raw mode, polling, terminal size and output writes.
namespace tui;
import std;
import view.graphics;

fn mouse_capture(out: u8[>..]&, enable: bool) {
    if enable { out.append("\x1b[?1000h\x1b[?1002h\x1b[?1006h"); }
    else { out.append("\x1b[?1006l\x1b[?1002l\x1b[?1000l"); }
}

fn enter(out: u8[>..]&, mouse: bool) {
    // Alternate screen, no autowrap, bracketed paste, focus reporting.
    out.append("\x1b[?1049h\x1b[?25l\x1b[?7l\x1b[?2004h\x1b[?1004h\x1b[2J\x1b[H");
    if mouse { mouse_capture(out, true); }
    // Push Kitty disambiguation and alternate keys. Unsupported terminals
    // ignore this sequence and continue using ordinary ESC prefixes.
    out.append("\x1b[>5u");
}

fn leave(out: u8[>..]&) {
    out.append("\x1b[?2026l\x1b[<u");
    mouse_capture(out, false);
    out.append("\x1b[?1004l\x1b[?2004l\x1b[?7h\x1b[0m\x1b[0 q\x1b[?25h\x1b[?1049l");
}

fn ansi_position(out: u8[>..]&, x: i64, y: i64) {
    format(out, "\x1b[", y + 1, ";", x + 1, "H");
}

fn ansi_color(out: u8[>..]&, component: i64, color: i64) {
    if color < 0 { return; }
    if color >= INDEXED { format(out, ";", component, ";5;", color - INDEXED); }
    else {
        format(out, ";", component, ";2;", (color >> 16) & 255,
            ";", (color >> 8) & 255, ";", color & 255);
    }
}

fn ansi_style(out: u8[>..]&, style: Style) {
    out.append("\x1b[0");
    if (style.add & BOLD) != 0 { out.append(";1"); }
    if (style.add & DIM) != 0 { out.append(";2"); }
    if (style.add & ITALIC) != 0 { out.append(";3"); }
    if style.underline == 1 { out.append(";4"); }
    else if style.underline > 1 { format(out, ";4:", style.underline); }
    if (style.add & SLOW_BLINK) != 0 { out.append(";5"); }
    if (style.add & RAPID_BLINK) != 0 { out.append(";6"); }
    if (style.add & REVERSED) != 0 { out.append(";7"); }
    if (style.add & HIDDEN) != 0 { out.append(";8"); }
    if (style.add & CROSSED_OUT) != 0 { out.append(";9"); }
    ansi_color(out, 38, style.fg);
    ansi_color(out, 48, style.bg);
    ansi_color(out, 58, style.underline_color);
    out.push('m');
}
