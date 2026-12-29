// helix-view/src/clipboard.rs. Programs receive literal argv and stdin.
// Both primary and ordinary selections retain their last yanked ranges
// in the register manager when there is no clipboard read protocol.
namespace clipboard;
import os;
import base64;
import json;
import loader.toml;
import platform.process;
import platform.linux;
import view.encoding;

struct Span { start: i64 = 0, end: i64 = 0 }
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
    return proc::which(bin,path);
}

fn detect() -> const u8[:] {
    var value: u8[>..] = [];
    if available("termux-clipboard-get") && available("termux-clipboard-set") { return "termux"; }
    if env("TMUX",value) && value.len > 0 && available("tmux") { return "tmux"; }
    value.clear();
    if env("WEZTERM_UNIX_SOCKET",value) && value.len > 0 && available("wezterm") { return "termcode"; }
    value.clear();
    if env("WAYLAND_DISPLAY",value) && value.len > 0 && available("wl-copy") && available("wl-paste") {
        return "wayland";
    }
    value.clear();
    if env("DISPLAY",value) && value.len > 0 {
        if available("xclip") { return "x-clip"; }
        if available("xsel") { return "x-sel"; }
    }
    if available("win32yank.exe") { return "win32-yank"; }
    return "termcode";
}

fn install(options: Options, data: const u8[:]) {
    selected = options;
    if selected.name.len == 0 { selected.name.append(detect()); }
    storage.clear();
    storage.append(data);
}

fn provider() -> const u8[:] {
    if selected.name.len == 0 { return detect(); }
    return selected.name[..];
}

fn bytes(data: const u8[:], span: Span) -> const u8[:] { data[span.start..span.end] }

fn describe(out: u8[>..]&) {
    let name = provider();
    out.append(name);
    if name == "custom" {
        format(out," (",bytes(storage,selected.commands[0]),"+",bytes(storage,selected.commands[1]),")");
    } else if name == "x-clip" { out.append(" (xclip)"); }
    else if name == "x-sel" { out.append(" (xsel)"); }
    else if name == "termux" { out.append(" (termux-clipboard-get+termux-clipboard-set)"); }
    else if name == "wayland" { out.append(" (wl-paste+wl-copy)"); }
    else if name == "win32-yank" { out.append(" (win32yank.exe)"); }
    else if name == "tmux" { out.append(" (tmux)"); }
    else if name == "pasteboard" { out.append(" (pbpaste+pbcopy)"); }
}

fn option(c: Options&, data: u8[>..]&, key: const u8[:], op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if key == "clipboard-provider" {
        if op == "get" { out.append(if c.name.len == 0 { detect() } else { c.name[..] }); return true; }
        if op != "set" { return false; }
        for kind in ["termcode","none","x-clip","x-sel","wayland","tmux","termux","win32-yank","pasteboard"] {
            if kind == value { c.name.clear(); c.name.append(kind); return true; }
        }
        return false;
    }
    let prefix = "clipboard-provider.custom.";
    if !starts_with(key,prefix) { return false; }
    let action,field,_ = split_once(key[prefix.len..],'.');
    let index = if action == "yank" { 0 } else if action == "paste" { 1 }
        else if action == "yank-primary" || action == "primary-yank" { 2 }
        else if action == "paste-primary" || action == "primary-paste" { 3 } else { -1 };
    if index < 0 || (field != "args" && field != "command") { return false; }
    if op == "get" {
        if field == "command" { out.append(bytes(data,c.commands[index])); }
        else {
            let args = bytes(data,c.args[index]);
            out.push('[');
            var first = true;
            if args.len > 0 {
                for arg in split(args,0) {
                    if !first { out.append(", "); }
                    first = false;
                    json::format_string(out,arg);
                }
            }
            out.push(']');
        }
        return true;
    }
    if op != "set" { return false; }
    let at = data.len;
    if field == "args" {
        if !toml::array(value,data,0) { return false; }
        c.args[index] = Span { start:at,end:data.len };
    } else {
        if value.len == 0 || contains(value,0) { return false; }
        data.append(value);
        c.commands[index] = Span { start:at,end:data.len };
    }
    c.name.clear();
    c.name.append("custom");
    true
}

fn valid(c: Options) -> bool {
    c.name != "custom" || (c.commands[0].end > c.commands[0].start && c.commands[1].end > c.commands[1].start)
}

fn transfer(primary: bool, write: bool, src: const u8[:], out: u8[>..]&) -> bool {
    let kind = provider();
    if kind == "none" { return write; }
    if kind == "termcode" {
        if !write { return false; }
        // Never mix terminal controls into a noninteractive buffer stream.
        if tty < 0 { return true; }
        var packet: u8[>..] = [];
        packet.append(if primary { "\x1b]52;p;" } else { "\x1b]52;c;" });
        base64::encode(packet,src);
        packet.append("\x1b\\");
        return unix::write_all(tty,packet);
    }
    if kind == "custom" {
        let i = (if primary { 2 } else { 0 })+(if write { 1 } else { 0 });
        let program = bytes(storage,selected.commands[i]);
        if program.len == 0 { return write; }
        return proc::run(program,bytes(storage,selected.args[i]),"",src,out) == 0 && (write || encoding::valid_utf8(out));
    }
    if kind == "wayland" {
        if write { return proc::run("wl-copy",if primary { "-p\0--type\0text/plain" } else { "--type\0text/plain" },"",src,out) == 0; }
        return proc::run("wl-paste",if primary { "-p\0--no-newline" } else { "--no-newline" },"","",out) == 0;
    }
    if kind == "x-clip" || kind == "x-sel" {
        var args: u8[>..] = [];
        args.append(if write { "-i" } else { "-o" });
        if !primary { args.append(if kind == "x-clip" { "\0-selection\0clipboard" } else { "\0-b" }); }
        return proc::run(if kind == "x-clip" { "xclip" } else { "xsel" },args,"",src,out) == 0;
    }
    if primary { return write; }
    if kind == "tmux" {
        return proc::run("tmux",if write { "load-buffer\0-w\0-" } else { "save-buffer\0-" },"",src,out) == 0;
    }
    if kind == "win32-yank" {
        return proc::run("win32yank.exe",if write { "-i\0--crlf" } else { "-o\0--lf" },"",src,out) == 0;
    }
    if kind == "pasteboard" { return proc::run(if write { "pbcopy" } else { "pbpaste" },"","",src,out) == 0; }
    if kind == "termux" {
        return proc::run(if write { "termux-clipboard-set" } else { "termux-clipboard-get" },"","",src,out) == 0;
    }
    false
}
