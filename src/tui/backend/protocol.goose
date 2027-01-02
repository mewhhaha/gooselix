// Discovery and lifetime of the extensions in helix-tui/backend/termina.rs.
// Replies use the same event decoder as keys. No blocking startup reads.
namespace tui;
import std;
import os;
import stdx.path;
import view.graphics;

// The preference that the terminal reports.
enum ThemeMode { Unknown, Dark, Light }

struct TerminalProtocol {
    active: bool = false,
    rgb: bool = false,
    reported_rgb: bool = false,
    force_rgb: bool = false,
    underlines: bool = false,
    force_underlines: bool = false,
    synchronized_output: bool = false,
    sync_reported: bool = false,
    device_reported: bool = false,
    reply_deadline: i64 = 0,
    mouse_active: bool = false,
    mode: ThemeMode = ThemeMode.Unknown,
    mode_updates: bool = false,
    keyboard: KeyboardProtocol = KeyboardProtocol.Auto,
    popup_border: PopupBorder = PopupBorder.None,
    flags_reported: bool = false,
    flags_pushed: bool = false,
    flags_pending: bool = false,
    flags_partial: bool = false,
    query_keyboard: bool = false,
    dynamic_background: bool = false,
    original_background: u8[..24] = "",
    background: i64 = -1,
    epoch: i64 = 0,
    adaptive: AdaptiveTheme = AdaptiveTheme {},
    theme: u8[..256] = "",
    // :theme, :config-reload and a new preference for light or dark read the
    // file again, even under the same name.
    reread: bool = false,
    uncolored: bool = false,
    // :theme replaces an adaptive theme until the terminal's preference changes.
    chosen: bool = false,
}

// One terminal spans all panes, popups and prompt overlays.
var protocol = TerminalProtocol {};

fn terminal_options(v: const Options&) {
    if protocol.force_rgb != v.true_color || protocol.force_underlines != v.undercurl {
        protocol.epoch += 1;
    }
    protocol.force_rgb = v.true_color;
    protocol.force_underlines = v.undercurl;
    if protocol.keyboard != v.kitty_keyboard_protocol {
        protocol.keyboard = v.kitty_keyboard_protocol;
        protocol.flags_reported = false;
        protocol.flags_pending = false;
        protocol.flags_partial = false;
        protocol.query_keyboard = protocol.keyboard == KeyboardProtocol.Auto;
    }
    protocol.popup_border = v.popup_border;
    protocol.adaptive = v.adaptive;
}

fn active_theme(name: const u8[:]) -> const u8[:] {
    if protocol.active && protocol.theme.len != 0 { return protocol.theme[..]; }
    name
}

fn requested_theme(name: const u8[:], preview: bool = false) -> const u8[:] {
    if preview || protocol.chosen { return name; }
    if protocol.adaptive.dark.len != 0 && protocol.adaptive.light.len != 0 {
        if protocol.mode == ThemeMode.Light { return protocol.adaptive.light[..]; }
        if protocol.mode == ThemeMode.Dark || protocol.adaptive.fallback.len == 0 { return protocol.adaptive.dark[..]; }
        return protocol.adaptive.fallback[..];
    }
    name
}

fn popup_border() -> bool { protocol.popup_border == PopupBorder.All || protocol.popup_border == PopupBorder.Popup }
fn menu_border() -> bool { protocol.popup_border == PopupBorder.All || protocol.popup_border == PopupBorder.Menu }
fn true_color() -> bool { !protocol.active || protocol.rgb || protocol.reported_rgb || protocol.force_rgb }
fn extended_underlines() -> bool { !protocol.active || protocol.underlines || protocol.force_underlines }

// ncurses stores extension names as NUL-terminated strings. Only presence
// matters for these four feature tests. Never execute terminfo strings.
fn terminfo_file(root: const u8[:], term: const u8[:], out: u8[>..]&) -> bool {
    if root.len == 0 || term.len == 0 { return false; }
    var file: u8[>..] = [];
    let hex = "0123456789abcdef";
    for style in 2 {
        file.clear();
        format(file, root, "/");
        if style == 0 { file.push(term[0]); }
        else { file.push(hex[term[0] >> 4]); file.push(hex[term[0] & 15]); }
        format(file, "/", term);
        let meta = path::metadata(file);
        if !path::regular(meta) || meta.size > 1048576 { continue; }
        out.clear();
        if path::load(file, out) && out.len >= 12 &&
           (starts_with(out, "\x1a\x01") || starts_with(out, "\x1e\x02")) { return true; }
    }
    false
}

fn terminfo_data(out: u8[>..]&) -> bool {
    var term: u8[>..] = [];
    if !env("TERM", term) || term.len == 0 || term.len > 255 || term[0] == '.' { return false; }
    for c in term { if c < 33 || c > 126 || c == '/' { return false; } }
    var dir: u8[>..] = [];
    if env("TERMINFO", dir) { if terminfo_file(dir, term, out) { return true; } }
    else if env("HOME", dir) {
        dir.append("/.terminfo");
        if terminfo_file(dir, term, out) { return true; }
    }
    dir.clear();
    if env("TERMINFO_DIRS", dir) {
        var pos = 0;
        for i in dir.len+1 {
            if i == dir.len || dir[i] == ':' {
                if terminfo_file(dir[pos..i], term, out) { return true; }
                pos = i + 1;
            }
        }
    }
    dir.clear();
    if env("PREFIX", dir) {
        for root in ["/etc/terminfo", "/lib/terminfo", "/share/terminfo"] {
            var inside: u8[>..] = [];
            format(inside, dir, root);
            if terminfo_file(inside, term, out) { return true; }
        }
    }
    for root in ["/etc/terminfo", "/lib/terminfo", "/usr/share/terminfo"] {
        if terminfo_file(root, term, out) { return true; }
    }
    false
}

fn detect_capabilities() {
    var data: u8[>..] = [];
    if env("COLORTERM", data) && (data == "truecolor" || data == "24bit") { protocol.rgb = true; }
    data.clear();
    if env("WSL_DISTRO_NAME", data) { protocol.rgb = true; }
    data.clear();
    if env("TERM_PROGRAM", data) && data == "WezTerm" { protocol.underlines = true; }
    data.clear();
    if env("VTE_VERSION", data) {
        let version, ok = parse_int(data);
        if ok && version >= 5102 { protocol.underlines = true; }
    }
    data.clear();
    protocol.dynamic_background = !env("TMUX", data);
    if terminfo_data(data) {
        if find(data, "\0RGB\0") >= 0 || find(data, "\0Tc\0") >= 0 ||
            (find(data, "\0setrgbf\0") >= 0 && find(data, "\0setrgbb\0") >= 0) { protocol.rgb = true; }
        if find(data, "\0Smulx\0") >= 0 || find(data, "\0Su\0") >= 0 { protocol.underlines = true; }
    }
}

fn probe_terminal(out: u8[>..]&, keyboard: KeyboardProtocol) {
    protocol = TerminalProtocol { active: true, synchronized_output: true,
                                  reply_deadline: clock_ns()+100000000,
                                  keyboard: keyboard, epoch: protocol.epoch + 1, .. };
    detect_capabilities();
    if keyboard == KeyboardProtocol.Auto { out.append("\x1b[?u"); }
    out.append("\x1b[?2026$p\x1b[?996n");
    out.append("\x1b[48;2;59;34;76m\x1b[58;2;59;34;76m\x1bP$qm\x1b\\\x1b[0m");
    if protocol.dynamic_background { out.append("\x1b]11;?\x1b\\"); }
    out.append("\x1b[c");
}

// Helix waits 100 ms for the device attributes. A terminal that stays
// silent has none of the extensions, but still gets the background.
fn probes_expired() -> bool {
    if !protocol.active || protocol.device_reported || clock_ns() < protocol.reply_deadline { return false; }
    finish_probes();
    true
}

// A terminal that answered only the last probe lacks synchronized output.
fn finish_probes() {
    protocol.device_reported = true;
    if !protocol.sync_reported { protocol.synchronized_output = false; }
}

// A private CSI response is never a user key, even when unexpected.
fn private_report(body: const u8[:], last: u8) {
    if !protocol.active { return; }
    if last == 'u' && protocol.keyboard == KeyboardProtocol.Auto {
        let flags, ok = parse_int(body);
        if !ok || flags < 0 { return; }
        protocol.flags_reported = true;
        if protocol.flags_pending {
            protocol.flags_partial = flags != 5;
            protocol.flags_pending = false;
        }
    } else if last == 'n' && (body == "997;1" || body == "997;2") {
        let mode = if body == "997;2" { ThemeMode.Light } else { ThemeMode.Dark };
        if mode != protocol.mode && protocol.adaptive.dark.len != 0 {
            protocol.chosen = false;
            protocol.reread = true;
        }
        protocol.mode = mode;
    } else if last == 'y' && starts_with(body, "2026;") {
        protocol.sync_reported = true;
        protocol.synchronized_output = body == "2026;1$" || body == "2026;2$";
    } else if last == 'c' && body.len > 0 {
        // Primary device attributes complete the startup probes.
        for ch in body { if ch != ';' && !ascii::is_digit(ch) { return; } }
        finish_probes();
    }
}

// Save only the color data from an OSC 11 reply. Never retain or replay
// arbitrary escape sequences received on stdin.
fn background_report(color: const u8[:]) {
    if !protocol.dynamic_background || protocol.original_background.len > 0 ||
       !starts_with(color, "rgb:") || color.len > 18 { return; }
    var digits = 0;
    var channels = 1;
    for c in color[4..] {
        if c == '/' {
            if digits == 0 || channels == 3 { return; }
            digits = 0;
            channels += 1;
        } else {
            if digits == 4 || ascii::hex_value(c) < 0 { return; }
            digits += 1;
        }
    }
    if channels == 3 && digits > 0 { protocol.original_background.append(color); }
}

fn graphic_report(s: const u8[:]) {
    if !protocol.active || !starts_with(s, "1$r") || !ends_with(s, "m") { return; }
    let before = true_color();
    let before_ul = extended_underlines();
    if find(s, "48;2;59;34;76") >= 0 || find(s, "48:2:59:34:76") >= 0 ||
       find(s, "48:2::59:34:76") >= 0 { protocol.reported_rgb = true; }
    if find(s, "58;2;59;34;76") >= 0 || find(s, "58:2:59:34:76") >= 0 ||
       find(s, "58:2::59:34:76") >= 0 { protocol.underlines = true; }
    if before != true_color() || before_ul != extended_underlines() { protocol.epoch += 1; }
}

// Only two control strings answer probes issued by this backend. Other
// terminal replies are consumed by the input decoder and ignored here.
fn string_report(bytes: const u8[:]) {
    if starts_with(bytes, "\x1b]11;") { background_report(bytes[5..]); }
    if starts_with(bytes, "\x1bP") { graphic_report(bytes[2..]); }
}

fn restore_background(out: u8[>..]&) {
    if protocol.background < 0 { return; }
    if protocol.original_background.len > 0 {
        format(out, "\x1b]11;", protocol.original_background, "\x1b\\");
    } else { out.append("\x1b]111\x1b\\"); }
    protocol.background = -1;
}

fn update_protocol(out: u8[>..]&, background: i64) {
    if !protocol.active { return; }
    if protocol.mode != ThemeMode.Unknown && !protocol.mode_updates {
        out.append("\x1b[?2031h");
        protocol.mode_updates = true;
    }
    let enable = protocol.keyboard == KeyboardProtocol.Enabled ||
        (protocol.keyboard == KeyboardProtocol.Auto && protocol.flags_reported && !protocol.flags_partial);
    if enable && !protocol.flags_pushed {
        out.append("\x1b[>5u");
        protocol.flags_pushed = true;
        if protocol.keyboard == KeyboardProtocol.Auto {
            protocol.flags_pending = true;
            out.append("\x1b[?u");
        }
    } else if !enable && protocol.flags_pushed {
        out.append("\x1b[<u");
        protocol.flags_pushed = false;
        protocol.flags_pending = false;
    }
    if protocol.query_keyboard {
        out.append("\x1b[?u");
        protocol.query_keyboard = false;
    }
    if !protocol.dynamic_background || protocol.background == background ||
       (protocol.original_background.len == 0 && !protocol.device_reported) { return; }
    if background < 0 || background >= INDEXED { restore_background(out); return; }
    let hex = "0123456789abcdef";
    out.append("\x1b]11;#");
    for i in 6 { out.push(hex[(background >> (4*(5-i))) & 15]); }
    out.append("\x1b\\");
    protocol.background = background;
}

fn restore_protocol(out: u8[>..]&) {
    if protocol.mode_updates { out.append("\x1b[?2031l"); }
    if protocol.flags_pushed { out.append("\x1b[<u"); }
    restore_background(out);
    protocol = TerminalProtocol { epoch: protocol.epoch + 1, .. };
}
