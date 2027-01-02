// helix-view/src/clipboard.rs. Programs receive literal argv and stdin.
// Both primary and ordinary selections retain their last yanked ranges
// in the register manager when there is no clipboard read protocol.
namespace clipboard;
import os;
import base64;
import core.chars;
import stdx.path;
import stdx.string_list;
import platform.process;
import platform.linux;
import view.encoding;
import view.settings;
import term.logging;

struct Span { start: i64 = 0, end: i64 = -1 }
struct Options {
    name: u8[..32] = "",
    commands: Span[4] = [Span {};4],
    args: Span[4] = [Span {};4],
}

var selected = Options {};
var storage: u8[>..] = [];
var tty: i64 = -1;

fn available(bin: const u8[:]) -> bool {
    var path: u8[>..] = [];
    return proc::which(bin, path);
}

// An empty variable counts as set, as in helix_stdx::env::env_var_is_set.
fn variable(name: const u8[:]) -> bool {
    var value: u8[>..] = [];
    return env(name, value);
}

fn detect() -> const u8[:] {
    if available("termux-clipboard-get") && available("termux-clipboard-set") { return "termux"; }
    if variable("TMUX") && available("tmux") { return "tmux"; }
    if variable("WEZTERM_UNIX_SOCKET") && available("wezterm") { return "termcode"; }
    if variable("WAYLAND_DISPLAY") && available("wl-copy") && available("wl-paste") { return "wayland"; }
    if variable("DISPLAY") {
        if available("xclip") { return "x-clip"; }
        // xsel can be installed without a reachable X server.
        var out: u8[>..] = [];
        if available("xsel") && proc::run("xsel", "-o\0-b", "", "", out) == 0 { return "x-sel"; }
    }
    if available("win32yank.exe") { return "win32-yank"; }
    return "termcode";
}

fn install(options: Options, data: const u8[:]) {
    selected = options;
    storage.clear();
    storage.append(data);
}

// The first use looks for the programs, which takes longer than a key.
fn provider() -> const u8[:] {
    if selected.name.len == 0 { selected.name.append(detect()); }
    selected.name[..]
}

fn bytes(data: const u8[:], span: Span) -> const u8[:] {
    if span.end < 0 { return ""; }
    data[span.start..span.end]
}

fn describe(out: u8[>..]&) {
    let name = provider();
    out.append(name);
    if name == "custom" {
        format(out, " (", bytes(storage, selected.commands[0]), "+", bytes(storage, selected.commands[1]), ")");
    } else if name == "x-clip" { out.append(" (xclip)"); }
    else if name == "x-sel" { out.append(" (xsel)"); }
    else if name == "termux" { out.append(" (termux-clipboard-get+termux-clipboard-set)"); }
    else if name == "wayland" { out.append(" (wl-paste+wl-copy)"); }
    else if name == "win32-yank" { out.append(" (win32yank.exe)"); }
    else if name == "tmux" { out.append(" (tmux)"); }
    else if name == "pasteboard" { out.append(" (pbpaste+pbcopy)"); }
}

fn action_index(action: const u8[:]) -> i64 {
    if action == "yank" { return 0; }
    if action == "paste" { return 1; }
    if action == "yank-primary" { return 2; }
    if action == "paste-primary" { return 3; }
    -1
}

fn provider_option(c: Options&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(if c.name.len == 0 { detect() } else { c.name[..] }); },
        Set => {
            let kinds = ["termcode", "none", "x-clip", "x-sel", "wayland", "tmux", "termux", "win32-yank",
                         "pasteboard"];
            if position(kinds, value) < 0 { return false; }
            c.name.clear();
            c.name.append(value);
        },
    }
    true
}

fn use_custom(c: Options&) {
    c.name.clear();
    c.name.append("custom");
}

// The program of one action, as action_index counts them.
fn command_option(c: Options&, data: u8[>..]&, action: i64, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(bytes(data, c.commands[action])); },
        Set => {
            let start = data.len;
            data.append(value);
            c.commands[action] = Span { start, data.len };
            use_custom(c);
        },
    }
    true
}

fn arguments_option(c: Options&, data: u8[>..]&, action: i64, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { string_list::write(bytes(data, c.args[action]), out); },
        Set => {
            let start = data.len;
            if !string_list::read(value, data) { return false; }
            c.args[action] = Span { start, data.len };
            use_custom(c);
        },
    }
    true
}

fn valid(c: Options) -> bool {
    c.name != "custom" || (c.commands[0].end >= 0 && c.commands[1].end >= 0)
}

fn write_only() -> bool {
    let kind = provider();
    return kind == "none" || kind == "termcode";
}

fn execute(program: const u8[:], args: const u8[:], src: const u8[:], out: u8[>..]&, err: u8[>..]&,
           mode: proc::Mode) -> bool {
    if contains(program, 0) || !string_list::usable(args) {
        err.append("nul byte found in provided data");
        return false;
    }
    var messages: u8[>..] = [];
    let status = proc::run(program, args, "", src, out, messages, mode);
    if status == -32 { err.append("failed to write to clipboard provider's stdin"); }
    else if status < 0 { path::os_error(err, status); }
    if status > 0 {
        var message: u8[>..] = [];
        format(message, "clipboard provider ", program, " failed with stderr: \"\"");
        hxlog::record(hxlog::ERROR, "helix_view::clipboard::external", message);
        err.append("clipboard provider command failed");
    }
    return status == 0;
}

fn store(program: const u8[:], args: const u8[:], src: const u8[:], err: u8[>..]&) -> bool {
    var out: u8[>..] = [];
    return execute(program, args, src, out, err, proc::Mode.Sink);
}

fn fetch(program: const u8[:], args: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    return execute(program, args, "", out, err, proc::Mode.Source);
}

fn write(primary: bool, src: const u8[:], err: u8[>..]&) -> bool {
    let kind = provider();
    if kind == "none" { return true; }
    if kind == "termcode" {
        // Never mix terminal controls into a noninteractive buffer stream.
        if tty < 0 { return true; }
        var packet: u8[>..] = [];
        packet.append(if primary { "\x1b]52;p;" } else { "\x1b]52;c;" });
        base64::encode(packet, src);
        packet.append("\x1b\\");
        return unix::write_all(tty, packet);
    }
    if kind == "custom" {
        let i = if primary { 3 } else { 1 };
        if primary && selected.commands[i].end < 0 { return true; }
        return store(bytes(storage, selected.commands[i]), bytes(storage, selected.args[i]), src, err);
    }
    if kind == "wayland" {
        return store("wl-copy", if primary { "-p\0--type\0text/plain" } else { "--type\0text/plain" }, src, err);
    }
    if kind == "x-clip" { return store("xclip", if primary { "-i" } else { "-i\0-selection\0clipboard" }, src, err); }
    if kind == "x-sel" { return store("xsel", if primary { "-i" } else { "-i\0-b" }, src, err); }
    // The remaining providers have no primary selection.
    if primary { return true; }
    if kind == "tmux" { return store("tmux", "load-buffer\0-w\0-", src, err); }
    if kind == "win32-yank" { return store("win32yank.exe", "-i\0--crlf", src, err); }
    return store(if kind == "pasteboard" { "pbcopy" } else { "termux-clipboard-set" }, "", src, err);
}

fn read(primary: bool, out: u8[>..]&, err: u8[>..]&) -> bool {
    let first = out.len;
    if !read_command(primary, out, err) { return false; }
    let at = hx::valid_bytes(out[first..]);
    if at == out.len-first { return true; }
    err.append("could not convert terminal output to UTF-8: ");
    encoding::describe_invalid(out[first..], at, err);
    out.pop_n(out.len-first);
    return false;
}

fn read_command(primary: bool, out: u8[>..]&, err: u8[>..]&) -> bool {
    let kind = provider();
    if write_only() {
        err.append("This clipboard provider does not support reading");
        return false;
    }
    if kind == "custom" {
        // As in Helix, reading the primary selection ignores yank-primary.
        return fetch(bytes(storage, selected.commands[0]), bytes(storage, selected.args[0]), out, err);
    }
    if kind == "wayland" {
        return fetch("wl-paste", if primary { "-p\0--no-newline" } else { "--no-newline" }, out, err);
    }
    if kind == "x-clip" { return fetch("xclip", if primary { "-o" } else { "-o\0-selection\0clipboard" }, out, err); }
    if kind == "x-sel" { return fetch("xsel", if primary { "-o" } else { "-o\0-b" }, out, err); }
    // Without a primary selection, reading it yields an empty string.
    if primary { return true; }
    if kind == "tmux" { return fetch("tmux", "save-buffer\0-", out, err); }
    if kind == "win32-yank" { return fetch("win32yank.exe", "-o\0--lf", out, err); }
    return fetch(if kind == "pasteboard" { "pbpaste" } else { "termux-clipboard-get" }, "", out, err);
}

fn clear(primary: bool) {
    var err: u8[>..] = [];
    if write(primary, "", err) { return; }
    hxlog::record(hxlog::ERROR, "helix_view::register", if primary { "Failed to clear primary clipboard: " }
                  else { "Failed to clear system clipboard: " }, err);
}
