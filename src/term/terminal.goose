// helix-term/src/application.rs and helix-tui's terminal backend.
// Terminal state belongs to this layer; commands and renderers never
// manipulate the tty directly.
namespace editor;
import os;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.position;
import core.selection;
import view.document;
import view.clipboard;
import view.editor;
import view.sync;
import view.files;
import view.writes;
import vcs.service;
import view.graphics;
import view.input;
import view.tree;
import platform.linux;
import stdx.path;
import tui.backend.termina;
import tui.buffer;
import tui.terminal;
import tui.widgets.list;
import term.application;
import term.configuration;
import term.handlers.auto_save;
import term.handlers.shell;
import term.commands.typed;
import term.application.handlers;
import term.input;
import term.commands.edit;
import term.commands.insert;
import term.commands.movement;
import term.render;
import term.ui.formatter;
import term.ui.text_decorations.diagnostics;
import dap.breakpoints;
import term.picker;
import term.ui.preview;
import lsp.result;

struct Terminal {
    input: i64 = 0,
    output: i64 = 1,
    signals: i64 = -1,
    original: u8[36] = [0;36],
    cols: i64 = 80,
    rows: i64 = 24,
    mouse: bool = true,
    pixels: bool = false,
    active: bool = false,
}

fn pixel_terminal() -> bool {
    var value: u8[>..] = [];
    if env("TMUX",value) || env("STY",value) || env("ZELLIJ",value) { return false; }
    for key in ["KITTY_WINDOW_ID","GHOSTTY_RESOURCES_DIR"] {
        value.clear();
        if env(key,value) && value.len > 0 { return true; }
    }
    value.clear();
    if env("TERM",value) && (find(value,"kitty") >= 0 || find(value,"ghostty") >= 0) { return true; }
    value.clear();
    return env("TERM_PROGRAM",value) && (value == "ghostty" || value == "kitty");
}

fn is_terminal(fd: i64) -> bool {
    var buf: u8[36] = [0;36];
    return unix::hx_tty(buf[..],fd,0x5401) == 0;
}

fn geometry(e: Editor&, tty: Terminal&) {
    var size: u8[8] = [0;8];
    if unix::hx_tty(size[..],tty.output,0x5413) < 0 { return; }
    let rows = path::number(size,0,2);
    let cols = path::number(size,2,2);
    if cols > 0 && rows > 0 {
        tty.cols = cols;
        tty.rows = rows;
        if tty.pixels {
            e.config.view.cell_width = path::number(size,4,2)/cols;
            e.config.view.cell_height = path::number(size,6,2)/rows;
        }
    }
    e.redraw = true;
}

fn raw(tty: Terminal&) -> bool {
    var term = tty.original;
    // cfmakeraw using the Linux kernel termios layout, VTIME=0, VMIN=1.
    term[0] = term[0] & 0x04;
    term[1] = term[1] & 0xfa;
    term[4] = term[4] & 0xfe;
    term[8] = (term[8] & 0xcf) | 0x30;
    term[9] = term[9] & 0xfe;
    term[12] = term[12] & 0xb4;
    term[13] = term[13] & 0x7f;
    term[22] = 0;
    term[23] = 1;
    if unix::hx_tty(term[..],tty.input,0x5402) < 0 { return false; }
    tty.active = true;
    var seq: u8[>..] = [];
    tui::enter(seq,tty.mouse);
    return unix::write_all(tty.output,seq);
}

fn restore(tty: Terminal&, frame: tui::Frame&) {
    if !tty.active { return; }
    var seq: u8[>..] = [];
    tui::clear_graphics(frame,seq);
    tui::leave(seq);
    let _ = unix::write_all(tty.output,seq);
    let _ = unix::hx_tty(tty.original[..],tty.input,0x5402);
    tty.active = false;
}

fn source_at(e: const Editor&, f: const tui::Frame&, view: i64, x: i64, y: i64) -> i64 {
    let source = tui::source_byte(f,x,y);
    if source >= 0 { return min(source,e.text.len); }
    let node = e.tree.nodes[view];
    let opts = display_options(e.config,e.docs[e.doc]);
    let col = max(0,x-node.area.x-node.vp.gutter)+node.vp.left;
    return tui::viewport_line(e.text,node.vp,opts,y-node.area.y,col);
}

fn mouse_event(e: Editor&, f: const tui::Frame&, key: const u8[:]) {
    if !e.config.mouse || e.ask_trust { return; }
    let kind,x,y = tui::parse_mouse(key);
    if kind.len == 0 { return; }
    let clicked = kind == "left" || kind == "right" || kind == "middle" ||
               kind == "alt-left" || kind == "alt-right" || kind == "alt-middle";
    if e.service_dialog {
        // The untitled code action menu is a popup. A click dismisses
        // it, then continues to the underlying view.
        if e.title.len > 0 { return; }
        if clicked { hide_picker(e); svc::dismiss(); }
        else if !starts_with(kind,"scroll-") { return; }
    }
    if e.popup.len > 0 {
        if clicked { e.popup.clear(); }
        else if tui::inside(f.popup_area,x,y) {
            if kind == "scroll-down" { e.popup_offset += 1; return; }
            if kind == "scroll-up" { e.popup_offset = max(0,e.popup_offset-1); return; }
        }
    }
    if (e.picker.len != 0 && !e.service_dialog) || e.completion {
        if starts_with(kind,"scroll-") { dispatch(e,if kind == "scroll-up" { "up" } else { "down" }); }
        else if kind == "left" {
            let item = tui::item_at(f,x,y);
            if item >= 0 {
                if e.completion { e.completion_selected = item; }
                else { e.choice = item; }
                dispatch(e,"ret");
            }
        }
        return;
    }
    if e.prompt_kind.len > 0 { return; }
    if kind != "move" { cancel_pending(e); }
    let view = tui::view_at(e.tree,x,y);
    if view == 0 { return; }
    if kind == "release" || kind == "alt-release" {
        let r = e.ranges[e.primary];
        if e.config.middle_click_paste && e.drag_anchor >= 0 &&
           (e.mouse_down.anchor != r.anchor || e.mouse_down.head != r.head) {
            let _ = yank(e,e.config.mouse_yank,true,false,"");
        }
        e.drag_anchor = -1;
        return;
    }
    if kind == "scroll-up" || kind == "scroll-down" {
        let amount = e.config.scroll_lines;
        if amount == 0 { return; }
        let down = kind == "scroll-down";
        if view == e.tree.focus {
            let old = e.count;
            e.count = abs(amount);
            let _ = scroll(e,if down { "scroll_down" } else { "scroll_up" });
            e.count = old;
        } else {
            let node .= e.tree.nodes[view];
            let doc = e.docs[node.doc];
            let opts = display_options(e.config,doc);
            let text = if e.doc == node.doc { e.text[..] } else { stored_text(doc) };
            tui::scroll_rows(text,node.vp,opts,if down { abs(amount) } else { -abs(amount) });
        }
        return;
    }
    let left = kind == "left" || kind == "alt-left";
    let right = kind == "release-right" || kind == "alt-release-right";
    let middle = kind == "release-middle" || kind == "alt-release-middle";
    if !left && !right && !middle && kind != "drag" { return; }
    if middle && !e.config.middle_click_paste { return; }
    if kind == "alt-release-middle" {
        paste_register(e,e.config.mouse_yank,Paste.Replace);
        return;
    }
    let node = e.tree.nodes[view];
    let gutter = x < node.area.x+node.vp.gutter;
    if y+1 >= node.area.y+node.area.height || (right && !gutter) || (middle && gutter) { return; }
    if kind == "drag" && (view != e.tree.focus || gutter || e.drag_anchor < 0) { return; }
    if tui::virtual_row(f,x,y) { return; }
    focus(e,view);
    let pos = source_at(e,f,view,x,y);
    if gutter {
        e.drag_anchor = -1;
        if e.docs[e.doc].path.len == 0 { return; }
        if left {
            sync_services(e);
            dap::edit_breakpoint("dap_toggle_breakpoint","",pos);
        } else if right {
            select(e,hx::point(pos));
            let _ = invoke_service(e,if kind == "alt-release-right" { "prepare_log" } else { "prepare_condition" },"");
        }
        return;
    }
    if left {
        if e.mode == Mode.Insert { checkpoint(e); }
        e.drag_anchor = pos;
        if kind == "alt-left" {
            e.ranges.push(hx::point(pos));
            e.primary = e.ranges.len-1;
            normalize(e);
        } else if e.mode == Mode.Select {
            select(e,hx::put_cursor(e.text,e.ranges[e.primary],pos,true));
        } else { select(e,hx::point(pos)); }
        e.mouse_down = e.ranges[e.primary];
    } else if kind == "drag" {
        e.ranges[e.primary] = hx::put_cursor(e.text,e.ranges[e.primary],pos,true);
        normalize(e);
    } else if middle {
        select(e,hx::point(pos));
        paste_register(e,e.config.mouse_yank,Paste.Before);
    }
    e.follow = true;
}

fn process_input(e: Editor&, frame: tui::Frame&, bytes: u8[>..]&, final: bool, paste_at: i64&) -> bool {
    var key: u8[>..] = [];
    var offset = 0;
    while offset < bytes.len && !e.quit && !e.suspended {
        if starts_with(bytes[offset..],tui::PASTE_START) {
            // Search each new chunk once, retaining enough trailing bytes
            // to recognize an end marker split across two tty reads.
            let start = offset+tui::PASTE_START.len;
            let scan = max(start,offset+paste_at);
            let stop = find(bytes[scan..],tui::PASTE_END);
            if stop < 0 {
                paste_at = bytes.len-offset-tui::PASTE_END.len+1;
                break;
            }
            pasted(e,bytes[start..scan+stop]);
            paste_at = 0;
            offset = scan+stop+tui::PASTE_END.len;
            continue;
        }
        let n = tui::decode(bytes[offset..],final,key);
        if n <= 0 { break; }
        if key == "focus" || key == "blur" {
            frame.terminal_focused = key == "focus";
            if key == "blur" { let _ = auto_save(e,true); }
            if key == "focus" { tui::invalidate(frame); }
        } else if starts_with(key,"mouse-") { mouse_event(e,frame,key); }
        else if key.len > 0 { dispatch(e,key); }
        offset += n;
    }
    if offset == 0 { return false; }
    for i in bytes.len-offset { bytes[i] = bytes[offset+i]; }
    bytes.pop_n(offset);
    sync_services(e);
    return true;
}

fn interactive(e: Editor&) -> bool {
    var tty = Terminal { mouse:e.config.mouse, pixels:pixel_terminal(), .. };
    if !is_terminal(0) || !is_terminal(1) {
        let fd = unix::hx_tty_open();
        if fd < 0 { fail(e,"No controlling terminal. Use --headless for noninteractive input."); return false; }
        tty.input = fd;
        tty.output = fd;
    }
    var frame = tui::Frame {};
    clipboard::tty = tty.output;
    defer {
        e.async_writes = false;
        let _ = collect_writes(e,true);
        clipboard::tty = -1;
        restore(tty,frame);
        if tty.input != 0 { let _ = unix::hx_close(tty.input); }
        if tty.signals >= 0 {
            let _ = unix::hx_close(tty.signals);
            let _ = unix::hx_signals(0);
        }
    }
    if unix::hx_tty(tty.original[..],tty.input,0x5401) < 0 { fail(e,"Unable to read terminal settings"); return false; }
    tty.signals = unix::hx_signals(1);
    if tty.signals < 0 || !raw(tty) { fail(e,"Unable to initialize terminal"); return false; }
    geometry(e,tty);
    e.async_writes = true;
    sync_services(e);
    var out: u8[>..] = [];
    var input: u8[>..] = [];
    var buf: u8[32768] = [0;32768];
    var signal: u8[128] = [0;128];
    var dirty = true;
    var last_byte = 0;
    var paste_at = 0;
    while !e.quit {
        if e.suspended {
            restore(tty,frame);
            let _ = unix::hx_suspend();
            if !raw(tty) { fail(e,"Unable to restore terminal"); return false; }
            geometry(e,tty);
            e.suspended = false;
            dirty = true;
        }
        if write_tick(e) { sync_services(e); dirty = true; }
        if service_tick(e) { dirty = true; }
        if shell_tick(e) { dirty = true; }
        if pick::preview_tick() { e.preview_index = -1; dirty = true; }
        if picker_tick(e) { sync_services(e); dirty = true; }
        if auto_save(e,false) { sync_services(e); dirty = true; }
        if tui::diagnostic_timeout(frame) == 0 { dirty = true; }
        if dirty || e.redraw {
            out.clear();
            if tty.mouse != e.config.mouse {
                tty.mouse = e.config.mouse;
                tui::mouse_capture(out,tty.mouse);
            }
            render(e,frame,tty.cols,tty.rows,out);
            if !unix::write_all(tty.output,out) { return false; }
            dirty = false;
        } else if tui::animation_timeout(frame) == 0 {
            out.clear();
            tui::animate(frame,out);
            if !unix::write_all(tty.output,out) { return false; }
        }
        // Wait for the rest of a traditional ESC-prefixed key without
        // ever treating a partial bracketed paste as editor commands.
        let escape = input.len > 0 && !starts_with(input,tui::PASTE_START);
        var timeout = if escape { 22 } else { 40 };
        timeout = save_timeout(e,timeout);
        if e.preparing.len > 0 || e.writes.len > 0 || svc::git_pending() || shell::running() { timeout = min(timeout,5); }
        if e.picker_busy { timeout = clamp((e.picker_due-clock_ns()+999999)/1000000,0,timeout); }
        let preview_ms = pick::preview_timeout();
        if preview_ms >= 0 { timeout = min(timeout,preview_ms); }
        let diagnostics = tui::diagnostic_timeout(frame);
        if diagnostics >= 0 { timeout = min(timeout,diagnostics); }
        let tick = tui::animation_timeout(frame);
        if tick >= 0 { timeout = min(timeout,tick); }
        let ready = unix::hx_poll(tty.input,tty.signals,1,timeout);
        if ready < 0 { fail(e,"Input polling failed"); return false; }
        if (ready & 2) != 0 && unix::hx_read(signal[..],tty.signals) == 128 {
            let code = path::number(signal,0,4);
            if code == 28 || code == 18 { geometry(e,tty); dirty = true; }
            else if code == 20 { e.suspended = true; continue; }
            else if code == 10 {
                refresh_config(e);
                sync_services(e);
                dirty = true;
            }
            else { e.quit = true; e.exit_code = (128+code) as i32; break; }
        }
        if (ready & 1) != 0 {
            let n = unix::hx_read(buf[..],tty.input);
            if n <= 0 { break; }
            input.append(buf[..n]);
            last_byte = clock_ns();
            dirty = process_input(e,frame,input,false,paste_at) || dirty;
        } else if escape && clock_ns()-last_byte >= 20000000 {
            dirty = process_input(e,frame,input,true,paste_at) || dirty;
        }
    }
    if !wait_for_saves(e) { return false; }
    sync_services(e);
    return true;
}
