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
import term.handlers.auto_save;
import term.application.handlers;
import term.commands.edit;
import term.commands.insert;
import term.commands.movement;
import term.render;
import term.picker;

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
    let row = node.vp.top+y-node.area.y;
    if row < 0 || row >= hx::line_count(e.text,e.docs[e.doc].revision) { return e.text.len; }
    let col = max(0,x-node.area.x-node.vp.gutter+node.vp.left);
    return hx::pos_at_visual_coords(e.text,hx::Position { row:row, col:col },e.docs[e.doc].tab_width);
}

fn mouse_event(e: Editor&, f: const tui::Frame&, key: const u8[:]) {
    if !e.config.mouse { return; }
    let kind,x,y = tui::parse_mouse(key);
    if kind.len == 0 { return; }
    if e.picker.len != 0 || e.completion {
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
    if e.prompt_kind.len > 0 || e.popup.len > 0 || e.ask_trust { return; }
    let view = tui::view_at(e.tree,x,y);
    if view == 0 { return; }
    if kind == "release" { e.drag_anchor = -1; return; }
    if kind == "scroll-up" || kind == "scroll-down" {
        let amount = e.config.scroll_lines;
        if amount == 0 { return; }
        let down = (kind == "scroll-down") == (amount > 0);
        if view == e.tree.focus {
            let old = e.count;
            e.count = abs(amount);
            let _ = scroll(e,if down { "scroll_down" } else { "scroll_up" });
            e.count = old;
        } else {
            let vp .= e.tree.nodes[view].vp;
            vp.top = max(0,vp.top+(if down { abs(amount) } else { -abs(amount) }));
        }
        return;
    }
    if kind != "left" && kind != "drag" && kind != "middle" { return; }
    focus(e,view);
    let node = e.tree.nodes[view];
    if y+1 >= node.area.y+node.area.height { return; }
    let pos = source_at(e,f,view,x,y);
    if kind == "left" {
        if e.mode == Mode.Insert { checkpoint(e); }
        e.drag_anchor = pos;
        if x < node.area.x+node.vp.gutter {
            select(e,hx::range(hx::line_start(e.text,pos),hx::next_line(e.text,pos)));
        } else { select(e,hx::point(pos)); }
    } else if kind == "drag" && e.drag_anchor >= 0 {
        let start = min(e.drag_anchor,e.text.len);
        if pos >= start { select(e,hx::range(start,hx::next_grapheme(e.text,pos))); }
        else { select(e,hx::range(hx::next_grapheme(e.text,start),pos)); }
    } else if kind == "middle" && e.config.middle_click_paste {
        select(e,hx::point(pos));
        paste_register(e,'*',Paste.Cursor);
        if e.mode != Mode.Insert { checkpoint(e); }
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
        if service_tick(e) { dirty = true; }
        if picker_tick(e) { sync_services(e); dirty = true; }
        if auto_save(e,false) { sync_services(e); dirty = true; }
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
        if e.picker_busy { timeout = clamp((e.picker_due-clock_ns()+999999)/1000000,0,timeout); }
        let tick = tui::animation_timeout(frame);
        if tick >= 0 { timeout = min(timeout,tick); }
        let ready = unix::hx_poll(tty.input,tty.signals,1,timeout);
        if ready < 0 { fail(e,"Input polling failed"); return false; }
        if (ready & 2) != 0 && unix::hx_read(signal[..],tty.signals) == 128 {
            let code = path::number(signal,0,4);
            if code == 28 { geometry(e,tty); dirty = true; }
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
    return true;
}
