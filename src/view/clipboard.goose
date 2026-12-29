// helix-view/src/clipboard.rs. Programs are run directly so text is never
// interpreted as a shell command. '+' is clipboard, '*' is primary selection.
namespace clipboard;
import os;
import platform.process;

fn available(bin: const u8[:]) -> bool {
    var path: u8[>..] = [];
    return proc::which(bin,path);
}

fn provider() -> const u8[:] {
    var value: u8[>..] = [];
    if env("WAYLAND_DISPLAY",value) && available("wl-copy") && available("wl-paste") { return "wayland"; }
    if env("DISPLAY",value) {
        if available("xclip") { return "xclip"; }
        if available("xsel") { return "xsel"; }
    }
    if env("TMUX",value) && available("tmux") { return "tmux"; }
    if available("win32yank.exe") { return "win32yank"; }
    return "none";
}

fn transfer(primary: bool, write: bool, src: const u8[:], out: u8[>..]&) -> bool {
    let kind = provider();
    if kind == "wayland" {
        if write { return proc::run("wl-copy",if primary { "--primary" } else { "" },"",src,out) == 0; }
        return proc::run("wl-paste",if primary { "-n\0--primary" } else { "-n" },"","",out) == 0;
    }
    var args: u8[>..] = [];
    if kind == "xclip" {
        args.append(if primary { "-selection\0primary\0" } else { "-selection\0clipboard\0" });
        args.append(if write { "-in" } else { "-out" });
        return proc::run("xclip",args,"",src,out) == 0;
    }
    if kind == "xsel" {
        args.append(if primary { "--primary\0" } else { "--clipboard\0" });
        args.append(if write { "--input" } else { "--output" });
        return proc::run("xsel",args,"",src,out) == 0;
    }
    if kind == "tmux" {
        return proc::run("tmux",if write { "load-buffer\0-" } else { "save-buffer\0-" },"",src,out) == 0;
    }
    if kind == "win32yank" {
        return proc::run("win32yank.exe",if write { "-i\0--crlf" } else { "-o\0--lf" },"",src,out) == 0;
    }
    return false;
}
