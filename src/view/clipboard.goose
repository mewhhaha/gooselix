// helix-view/src/clipboard.rs. Programs receive literal argv and stdin.
// Both primary and ordinary selections retain their last yanked ranges
// in the register manager when there is no clipboard read protocol.
namespace clipboard;
import os;
import base64;
import core.chars;
import stdx.named;
import stdx.path;
import stdx.string_list;
import platform.process;
import platform.linux;
import view.encoding;
import view.settings;
import term.logging;

struct Span { start: i64 = 0, end: i64 = -1 }

enum Provider { Detect, None, Termcode, XClip, XSel, Wayland, Tmux, Termux, Win32Yank, Pasteboard, Custom }

// The ones that the config can choose by name, which also says how `:get`
// and `:show-clipboard-provider` call them.
let PROVIDERS: Named<Provider>[9] = [
    Named { "termcode", Provider.Termcode }, Named { "none", Provider.None },
    Named { "x-clip", Provider.XClip }, Named { "x-sel", Provider.XSel },
    Named { "wayland", Provider.Wayland }, Named { "tmux", Provider.Tmux },
    Named { "termux", Provider.Termux }, Named { "win32-yank", Provider.Win32Yank },
    Named { "pasteboard", Provider.Pasteboard },
];

struct Options {
    provider: Provider = Provider.Detect,
    commands: Span[4] = [Span {};4],
    args: Span[4] = [Span {};4],
}

var selected = Options {};
var storage: u8[>..] = [];
var tty: i64 = -1;

fn available(bin: const u8[:]) -> bool {
    var path: u8[>..] = [];
    proc::which(bin, path)
}

// An empty variable counts as set, as in helix_stdx::env::env_var_is_set.
fn variable(name: const u8[:]) -> bool {
    var value: u8[>..] = [];
    env(name, value)
}

fn detect() -> Provider {
    if available("termux-clipboard-get") && available("termux-clipboard-set") { return Provider.Termux; }
    if variable("TMUX") && available("tmux") { return Provider.Tmux; }
    if variable("WEZTERM_UNIX_SOCKET") && available("wezterm") { return Provider.Termcode; }
    if variable("WAYLAND_DISPLAY") && available("wl-copy") && available("wl-paste") { return Provider.Wayland; }
    if variable("DISPLAY") {
        if available("xclip") { return Provider.XClip; }
        // xsel can be installed without a reachable X server.
        var out: u8[>..] = [];
        if available("xsel") && proc::run("xsel", "-o\0-b", "", "", out) == 0 { return Provider.XSel; }
    }
    if available("win32yank.exe") { return Provider.Win32Yank; }
    Provider.Termcode
}

fn install(options: Options, data: const u8[:]) {
    selected = options;
    storage.clear();
    storage.append(data);
}

// The first use looks for the programs, which takes longer than a key.
fn provider() -> Provider {
    if selected.provider == Provider.Detect { selected.provider = detect(); }
    selected.provider
}

fn provider_name(provider: Provider) -> const u8[:] {
    for known in PROVIDERS { if known.value == provider { return known.name; } }
    "custom"
}

fn bytes(data: const u8[:], span: Span) -> const u8[:] {
    if span.end < 0 { return ""; }
    data[span.start..span.end]
}

fn describe(out: u8[>..]&) {
    let provider = provider();
    out.append(provider_name(provider));
    match provider {
        Custom => format(out, " (", bytes(storage, selected.commands[0]), "+", bytes(storage, selected.commands[1]), ")"),
        XClip => out.append(" (xclip)"),
        XSel => out.append(" (xsel)"),
        Termux => out.append(" (termux-clipboard-get+termux-clipboard-set)"),
        Wayland => out.append(" (wl-paste+wl-copy)"),
        Win32Yank => out.append(" (win32yank.exe)"),
        Tmux => out.append(" (tmux)"),
        Pasteboard => out.append(" (pbpaste+pbcopy)"),
        Detect, None, Termcode => {},
    }
}

// The places of the commands of a custom provider.
let ACTIONS: const u8[:][4] = ["yank", "paste", "yank-primary", "paste-primary"];

fn provider_option(c: Options&, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(provider_name(if c.provider == Provider.Detect { detect() } else { c.provider })); },
        Set => {
            let provider, known = PROVIDERS.named(value);
            if !known { return false; }
            c.provider = provider;
        },
    }
    true
}

// The program of one of the actions.
fn command_option(c: Options&, data: u8[>..]&, action: i64, access: tui::Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(bytes(data, c.commands[action])); },
        Set => {
            let start = data.len;
            data.append(value);
            c.commands[action] = Span { start, data.len };
            c.provider = Provider.Custom;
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
            c.provider = Provider.Custom;
        },
    }
    true
}

fn valid(c: Options) -> bool {
    c.provider != Provider.Custom || (c.commands[0].end >= 0 && c.commands[1].end >= 0)
}

fn write_only() -> bool {
    let provider = provider();
    provider == Provider.None || provider == Provider.Termcode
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
    status == 0
}

fn store(program: const u8[:], args: const u8[:], src: const u8[:], err: u8[>..]&) -> bool {
    var out: u8[>..] = [];
    execute(program, args, src, out, err, proc::Mode.Sink)
}

fn fetch(program: const u8[:], args: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    execute(program, args, "", out, err, proc::Mode.Source)
}

fn write_terminal(primary: bool, src: const u8[:]) -> bool {
    // Never mix terminal controls into a noninteractive buffer stream.
    if tty < 0 { return true; }
    var packet: u8[>..] = [];
    packet.append(if primary { "\x1b]52;p;" } else { "\x1b]52;c;" });
    base64::encode(packet, src);
    packet.append("\x1b\\");
    unix::write_all(tty, packet)
}

// Providers without a primary selection ignore it.
fn write(primary: bool, src: const u8[:], err: u8[>..]&) -> bool {
    match provider() {
        Detect, None => true,
        Termcode => write_terminal(primary, src),
        Custom => {
            let i = if primary { 3 } else { 1 };
            if primary && selected.commands[i].end < 0 { return true; }
            return store(bytes(storage, selected.commands[i]), bytes(storage, selected.args[i]), src, err);
        },
        Wayland => store("wl-copy", if primary { "-p\0--type\0text/plain" } else { "--type\0text/plain" }, src, err),
        XClip => store("xclip", if primary { "-i" } else { "-i\0-selection\0clipboard" }, src, err),
        XSel => store("xsel", if primary { "-i" } else { "-i\0-b" }, src, err),
        Tmux => primary || store("tmux", "load-buffer\0-w\0-", src, err),
        Win32Yank => primary || store("win32yank.exe", "-i\0--crlf", src, err),
        Pasteboard => primary || store("pbcopy", "", src, err),
        Termux => primary || store("termux-clipboard-set", "", src, err),
    }
}

fn read(primary: bool, out: u8[>..]&, err: u8[>..]&) -> bool {
    let first = out.len;
    if !read_command(primary, out, err) { return false; }
    let at = hx::valid_bytes(out[first..]);
    if at == out.len-first { return true; }
    err.append("could not convert terminal output to UTF-8: ");
    encoding::describe_invalid(out[first..], at, err);
    out.pop_n(out.len-first);
    false
}

// A provider without a primary selection yields an empty one.
fn read_command(primary: bool, out: u8[>..]&, err: u8[>..]&) -> bool {
    match provider() {
        Detect, None, Termcode => {
            err.append("This clipboard provider does not support reading");
            return false;
        },
        // As in Helix, reading the primary selection ignores yank-primary.
        Custom => fetch(bytes(storage, selected.commands[0]), bytes(storage, selected.args[0]), out, err),
        Wayland => fetch("wl-paste", if primary { "-p\0--no-newline" } else { "--no-newline" }, out, err),
        XClip => fetch("xclip", if primary { "-o" } else { "-o\0-selection\0clipboard" }, out, err),
        XSel => fetch("xsel", if primary { "-o" } else { "-o\0-b" }, out, err),
        Tmux => primary || fetch("tmux", "save-buffer\0-", out, err),
        Win32Yank => primary || fetch("win32yank.exe", "-o\0--lf", out, err),
        Pasteboard => primary || fetch("pbpaste", "", out, err),
        Termux => primary || fetch("termux-clipboard-get", "", out, err),
    }
}

fn clear(primary: bool) {
    var err: u8[>..] = [];
    if write(primary, "", err) { return; }
    hxlog::record(hxlog::ERROR, "helix_view::register", if primary { "Failed to clear primary clipboard: " }
                  else { "Failed to clear system clipboard: " }, err);
}
