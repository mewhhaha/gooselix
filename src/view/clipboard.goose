// helix-view/src/clipboard.rs. Programs receive literal argv and stdin.
// Both primary and ordinary selections retain their last yanked ranges
// in the register manager when there is no clipboard read protocol.
namespace clipboard;
import os;
import base64;
import stdx.string_list;
import platform.process;
import platform.linux;
import view.encoding;
import stdx.path;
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
// Why the last transfer failed, in the words of Helix's ClipboardError.
var failure: u8[>..] = [];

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

fn bytes(data: const u8[:], span: Span) -> const u8[:] {
    if span.end < 0 { return ""; }
    data[span.start..span.end]
}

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

fn action_index(action: const u8[:]) -> i64 {
    if action == "yank" { return 0; }
    if action == "paste" { return 1; }
    if action == "yank-primary" { return 2; }
    if action == "paste-primary" { return 3; }
    -1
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
    let index = action_index(action);
    if index < 0 || (field != "args" && field != "command") { return false; }
    if op == "get" {
        if field == "command" { out.append(bytes(data,c.commands[index])); }
        else {
            string_list::write(bytes(data,c.args[index]),out);
        }
        return true;
    }
    if op != "set" { return false; }
    let at = data.len;
    if field == "args" {
        if !string_list::read(value,data) { return false; }
        c.args[index] = Span { start:at,end:data.len };
    } else {
        data.append(value);
        c.commands[index] = Span { start:at,end:data.len };
    }
    c.name.clear();
    c.name.append("custom");
    true
}

fn valid(c: Options) -> bool {
    c.name != "custom" || (c.commands[0].end >= 0 && c.commands[1].end >= 0)
}

// Exchange data with a program. Text it returns has to be valid UTF-8.
fn command(program: const u8[:], args: const u8[:], write: bool, src: const u8[:], out: u8[>..]&) -> bool {
    if !string_list::usable(args) {
        failure.append("nul byte found in provided data");
        return false;
    }
    let status = proc::run(program,args,"",src,out);
    if status < 0 { path::os_error(failure,status); return false; }
    if status > 0 {
        var message: u8[>..] = [];
        format(message,"clipboard provider ",program," failed with stderr: \"\"");
        hxlog::record(hxlog::ERROR,"helix_view::clipboard::external",message);
        failure.append("clipboard provider command failed");
        return false;
    }
    if !write && !encoding::valid_utf8(out) {
        failure.append("could not convert terminal output to UTF-8: ");
        encoding::utf8_error(out,failure);
        return false;
    }
    true
}

fn transfer(primary: bool, write: bool, src: const u8[:], out: u8[>..]&) -> bool {
    failure.clear();
    let kind = provider();
    if kind == "none" || kind == "termcode" {
        if !write { failure.append("This clipboard provider does not support reading"); return false; }
        // Never mix terminal controls into a noninteractive buffer stream.
        if kind == "none" || tty < 0 { return true; }
        var packet: u8[>..] = [];
        packet.append(if primary { "\x1b]52;p;" } else { "\x1b]52;c;" });
        base64::encode(packet,src);
        packet.append("\x1b\\");
        return unix::write_all(tty,packet);
    }
    if kind == "custom" {
        var i = (if primary { 2 } else { 0 })+(if write { 1 } else { 0 });
        // Helix always reads with the ordinary command. Prefer the one for
        // the primary selection when the configuration has it.
        if i == 2 && selected.commands[i].end < 0 { i = 0; }
        if selected.commands[i].end < 0 { return true; }
        return command(bytes(storage,selected.commands[i]),bytes(storage,selected.args[i]),write,src,out);
    }
    if kind == "wayland" {
        if write { return command("wl-copy",if primary { "-p\0--type\0text/plain" } else { "--type\0text/plain" },write,src,out); }
        return command("wl-paste",if primary { "-p\0--no-newline" } else { "--no-newline" },write,src,out);
    }
    if kind == "x-clip" || kind == "x-sel" {
        var args: u8[>..] = [];
        args.append(if write { "-i" } else { "-o" });
        if !primary { args.append(if kind == "x-clip" { "\0-selection\0clipboard" } else { "\0-b" }); }
        return command(if kind == "x-clip" { "xclip" } else { "xsel" },args,write,src,out);
    }
    // The others have no primary selection. It reads as empty text.
    if primary { return true; }
    if kind == "tmux" {
        return command("tmux",if write { "load-buffer\0-w\0-" } else { "save-buffer\0-" },write,src,out);
    }
    if kind == "win32-yank" {
        return command("win32yank.exe",if write { "-i\0--crlf" } else { "-o\0--lf" },write,src,out);
    }
    if kind == "pasteboard" { return command(if write { "pbcopy" } else { "pbpaste" },"",write,src,out); }
    return command(if write { "termux-clipboard-set" } else { "termux-clipboard-get" },"",write,src,out);
}

fn clear(primary: bool) {
    var ignored: u8[>..] = [];
    if transfer(primary,true,"",ignored) { return; }
    hxlog::record(hxlog::ERROR,"helix_view::register",if primary { "Failed to clear primary clipboard: " }
                  else { "Failed to clear system clipboard: " },failure);
}
