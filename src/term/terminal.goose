// helix-term/src/application.rs and helix-tui's terminal backend.
// Terminal state belongs to this layer; commands and renderers never
// manipulate the tty directly.
namespace editor;
import binary;
import os;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.position;
import core.selection;
import core.syntax.patience;
import view.document;
import view.clipboard;
import view.editor;
import view.register;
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
import term.application;
import term.ui.cursor_graphics;
import term.configuration;
import term.handlers.auto_save;
import term.handlers.shell;
import term.commands.typed;
import term.application.handlers;
import term.application.event_batch;
import term.application.read_ahead;
import term.input;
import term.mouse;
import term.commands.edit;
import term.commands.insert;
import term.commands.movement;
import term.commands.search;
import term.render;
import term.ui.formatter;
import term.ui.syntax;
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

const SIGHUP = 1;
const SIGUSR1 = 10;
const SIGCONT = 18;
const SIGTSTP = 20;
const SIGWINCH = 28;

fn pixel_terminal() -> bool {
    var value: u8[>..] = [];
    if env("TMUX", value) || env("STY", value) || env("ZELLIJ", value) { return false; }
    value.clear();
    if env("TERM", value) && (value == "xterm-kitty" || value == "xterm-ghostty") { return true; }
    value.clear();
    env("TERM_PROGRAM", value) && (value == "ghostty" || value == "kitty")
}

fn is_terminal(fd: i64) -> bool {
    var buf: u8[36] = [0;36];
    unix::hx_tty(buf[..], fd, 0x5401) == 0
}

fn geometry(e: Editor&, tty: Terminal&) {
    var size: u8[8] = [0;8];
    if unix::hx_tty(size[..], tty.output, 0x5413) < 0 { return; }
    let rows: i64 = binary::u16le(size, 0);
    let cols: i64 = binary::u16le(size, 2);
    if cols > 0 && rows > 0 {
        tty.cols = cols;
        tty.rows = rows;
        if tty.pixels {
            e.config.view.cell_width = binary::u16le(size, 4)/cols;
            e.config.view.cell_height = binary::u16le(size, 6)/rows;
        }
    }
    e.redraw = true;
}

fn raw(tty: Terminal&, keyboard: tui::KeyboardProtocol) -> bool {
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
    // Keys typed before this point went through the cooked line discipline, which
    // changes some of them. Drop them (TCSETSF) like termina.
    if unix::hx_tty(term[..], tty.input, 0x5404) < 0 { return false; }
    tty.active = true;
    var seq: u8[>..] = [];
    tui::enter(seq, tty.mouse, keyboard);
    unix::write_all(tty.output, seq)
}

fn restore(tty: Terminal&, frame: tui::Frame&) {
    if !tty.active { return; }
    var seq: u8[>..] = [];
    tui::clear_graphics(frame, seq);
    tui::leave(seq);
    let _ = unix::write_all(tty.output, seq);
    let _ = unix::hx_tty(tty.original[..], tty.input, 0x5402);
    tty.active = false;
}

// Popup geometry and picker page sizes depend on the preceding render.
fn can_batch_terminal_keys(e: const Editor&) -> bool {
    !e.ask_trust && !e.service_dialog && !e.completion && svc::questions.len == 0 &&
    !prompting(e) && !picking(e) && e.popup.len == 0
}

// Whether a byte after Escape can belong to a report instead of a key.
fn begins_report(byte: u8) -> bool {
    byte == '[' || byte == ']' || byte == 'O' || byte == 'P' || byte == '_'
}

fn process_input(e: Editor&, frame: tui::Frame&, input: TerminalEvents&, final: bool) -> bool {
    svc::before_input();
    let deadline = clock_ns()+KEY_BATCH_NS;
    let batch = can_batch_terminal_keys(e);
    var events = 0;
    var consumed = false;
    while !e.quit && !e.suspended && next_ready(input, final) {
        let key = input.key[..];
        let before = e.revision;
        // DECSET 1003 reports motion without a pressed button. As in
        // EditorView, leave pending keymaps, idle work and the frame alone.
        if starts_with(key, "mouse-move:") {
            consume_event(input);
            if !input.pending || clock_ns() >= deadline { break; }
            continue;
        }
        let ordinary = batchable_event(key);
        if events > 0 && !ordinary { break; }
        if ordinary && key.len != 0 {
            frame.provisional_mouse = false;
            frame.provisional = false;
            if !picking(e) && !prompting(e) { svc::defer_inlays(e.config.idle_timeout); }
            if batch { read_ahead(e, input); }
            dispatch(e, key, input.decoder.shifted_char);
            input.size += e.typed_ahead.len;
            e.typed_ahead.clear();
        } else if key == "paste" {
            if !picking(e) && !prompting(e) { svc::defer_inlays(e.config.idle_timeout); }
            let start = input.offset+tui::PASTE_START.len;
            let end = input.offset+input.size-tui::PASTE_END.len;
            pasted(e, input.bytes[start..end]);
        } else if key == "focus" || key == "blur" {
            frame.terminal_focused = key == "focus";
            if key == "blur" { let _ = auto_save(e, true); }
        }
        let mouse = starts_with(key, "mouse-");
        let handled = !mouse || mouse_event(e, frame, key);
        if mouse { uncover(e); }
        if !handled { tui::show_when_settled(frame); }
        consumed = consumed || handled;
        consume_event(input);
        events += 1;
        // Helix notifies servers of each edit. Full snapshots of a burst
        // replace each other, but incremental changes stay apart.
        if e.revision != before && svc::incremental() { sync_services(e); }
        if !batch || !ordinary || !input.pending ||
           !can_batch_terminal_keys(e) || clock_ns() >= deadline { break; }
    }
    if events == 0 { return false; }
    sync_services(e);
    consumed
}

fn present_frame(e: Editor&, tty: Terminal&, frame: tui::Frame&, out: u8[>..]&) -> bool {
    out.clear();
    if tty.mouse != e.config.mouse {
        tty.mouse = e.config.mouse;
        tui::mouse_capture(out, tty.mouse);
    }
    ts::begin_frame();
    render(e, frame, tty.cols, tty.rows, out);
    ts::end_frame();
    // A key makes the view follow the cursor once. Hints and colors that
    // arrive afterwards can push the cursor out of the view, as in Helix.
    e.follow = false;
    if !unix::write_all(tty.output, out) { return false; }
    if frame.graphics.placement_pending { tui::start_terminal_playback(frame.graphics, clock_ns()); }
    true
}

fn open_terminal(e: Editor&, tty: Terminal&) -> bool {
    if !is_terminal(0) || !is_terminal(1) {
        let fd = unix::hx_tty_open();
        if fd < 0 { fail(e, "No controlling terminal. Use --headless for noninteractive input."); return false; }
        tty.input = fd;
        tty.output = fd;
    }
    clipboard::tty = tty.output;
    if unix::hx_tty(tty.original[..], tty.input, 0x5401) < 0 { fail(e, "Unable to read terminal settings"); return false; }
    tty.signals = unix::hx_signals(1);
    if tty.signals < 0 || !raw(tty, e.config.view.kitty_keyboard_protocol) {
        fail(e, "Unable to initialize terminal");
        return false;
    }
    geometry(e, tty);
    true
}

fn close_terminal(e: Editor&, tty: Terminal&, frame: tui::Frame&) {
    e.async_writes = false;
    ts::interactive = false;
    let _ = collect_writes(e, true);
    clipboard::tty = -1;
    restore(tty, frame);
    if tty.input != 0 { let _ = unix::hx_close(tty.input); }
    if tty.signals >= 0 {
        let _ = unix::hx_close(tty.signals);
        let _ = unix::hx_signals(0);
    }
}

// Leave the terminal to the shell until it continues the editor.
fn suspend(e: Editor&, tty: Terminal&, frame: tui::Frame&) -> bool {
    if e.service_active {
        svc::suspend_git();
        svc::suspend_tags();
        svc::stop_word_index();
        svc::cancel_local_completion();
    }
    restore(tty, frame);
    let _ = unix::hx_suspend();
    if !raw(tty, e.config.view.kitty_keyboard_protocol) { fail(e, "Unable to restore terminal"); return false; }
    geometry(e, tty);
    e.suspended = false;
    true
}

// Take the results of everything that runs beside the editor, and say whether
// they change the frame.
fn background_tick(e: Editor&, frame: const tui::Frame&) -> bool {
    var changed = false;
    if write_tick(e) { sync_services(e); changed = true; }
    if service_tick(e) { changed = true; }
    if shell_tick(e) { changed = true; }
    if pick::preview_tick() { e.preview_index = -1; changed = true; }
    if picker_tick(e) { uncover(e); sync_services(e); changed = true; }
    if auto_save(e, false) { sync_services(e); changed = true; }
    if tui::diagnostic_timeout(frame) == 0 || tui::probes_expired() { changed = true; }
    if ts::replies_arrived() || (ts::frame.pending && tui::lexer_due(frame, false)) { changed = true; }
    changed
}

// The keys and signals come first in the list of what wakes the editor up.
const KEYS = 0;
const SIGNALS = 1;

// A slow read can split the opening marker of a paste, a Kitty key report or
// a single character. Only time out ambiguous keys.
fn escape_wait(input: const TerminalEvents&) -> i64 {
    if input.pending || !tui::escape_timeout(input.bytes) { return -1; }
    max(0, (if input.bytes == "\x1b_" { PREFIX_NS } else { 0 })-(clock_ns()-input.last_byte))
}

fn sleep(e: Editor&, tty: Terminal, frame: const tui::Frame&, input: const TerminalEvents&, w: unix::Wakeups&) -> bool {
    w.list.clear();
    w.timeout = 40;
    unix::watch(w, tty.input);
    unix::watch(w, tty.signals);
    if input.pending || pending_regex(e) { w.timeout = 0; return unix::sleep(w); }
    let escape = escape_wait(input);
    if escape >= 0 { unix::wake_within(w, escape/1000000); }
    w.timeout = completion_wait(e, save_timeout(e, w.timeout));
    svc::watch_servers(w);
    dap::watch_adapters(w);
    w.timeout = svc::inlay_timeout(w.timeout);
    watch_saves(e, w);
    svc::watch_git(w);
    svc::watch_local_completions(w);
    shell::watch(w);
    ts::watch_replies(w);
    w.timeout = picker_timeout(e, w.timeout);
    unix::watch(w, search_socket(e));
    for due in [pick::preview_timeout(), tui::diagnostic_timeout(frame), tui::animation_timeout(frame)] {
        if due >= 0 { unix::wake_within(w, due); }
    }
    unix::sleep(w)
}

fn handle_signal(e: Editor&, tty: Terminal&, code: i64) {
    match code {
        SIGWINCH, SIGCONT => { geometry(e, tty); },
        SIGTSTP => { e.suspended = true; },
        SIGUSR1 => { refresh_config(e); sync_services(e); e.redraw = true; },
        // SIGINT and SIGTERM end the session like :quit-all!. Rust has no
        // handler for SIGHUP, which ends it with the signal's own status.
        _ => {
            e.quit = true;
            if code == SIGHUP { e.exit_code = 129; }
        },
    }
}

fn read_keys(tty: Terminal, input: TerminalEvents&) -> bool {
    var bytes: u8[32768] = [0;32768];
    let n = unix::hx_read(bytes[..], tty.input);
    if n <= 0 { return false; }
    // The Escape key before it was the start of a report after all. A single
    // byte is a key that someone typed.
    if n > 1 && clock_ns()-input.escaped_at < PREFIX_NS && begins_report(bytes[0]) { input.bytes.push(27); }
    input.escaped_at = -PREFIX_NS;
    input.bytes.append(bytes[..n]);
    input.pending = true;
    input.last_byte = clock_ns();
    true
}

fn interactive(e: Editor&) -> bool {
    var tty = Terminal { mouse: e.config.mouse, pixels: pixel_terminal(), .. };
    var frame = tui::Frame {};
    defer { close_terminal(e, tty, frame); }
    if !open_terminal(e, tty) { return false; }
    e.async_writes = true;
    ts::interactive = true;
    sync_services(e);
    svc::defer_inlays(e.config.idle_timeout);
    var out: u8[>..] = [];
    var input = TerminalEvents {};
    var wakeups = unix::Wakeups {};
    var signal: u8[128] = [0;128];
    var dirty = true;
    while !e.quit {
        if e.suspended {
            if !suspend(e, tty, frame) { return false; }
            dirty = true;
        }
        if background_tick(e, frame) { dirty = true; }
        // Drain queued keys first. A newer pattern can supersede an
        // expensive preview without exposing a partial selection.
        if !dirty && !input.pending && pending_regex(e) { dirty = regex_preview_tick(e, clock_ns()+REGEX_SLICE_NS); }
        if dirty || e.redraw {
            if !present_frame(e, tty, frame, out) { return false; }
            dirty = false;
        } else if tui::animation_timeout(frame) == 0 {
            out.clear();
            tui::animate(frame, out);
            if !unix::write_all(tty.output, out) { return false; }
        }
        if !sleep(e, tty, frame, input, wakeups) { fail(e, "Input polling failed"); return false; }
        let typed = unix::woken_by(wakeups, KEYS);
        if unix::woken_by(wakeups, SIGNALS) && unix::hx_read(signal[..], tty.signals) == 128 {
            handle_signal(e, tty, binary::u32le(signal, 0));
            if e.suspended { continue; }
            if e.quit { break; }
            // A resize, resume, or config reload can move panes and their
            // hit targets. Present that layout before dispatching queued
            // events, then consume them in this same poll iteration even
            // if more resize notifications are waiting.
            if input.pending || typed {
                if !present_frame(e, tty, frame, out) { return false; }
                dirty = false;
            }
        }
        var final = false;
        if !input.pending && typed {
            if !read_keys(tty, input) { break; }
        } else if escape_wait(input) == 0 {
            if input.bytes != "\x1b_" { input.escaped_at = clock_ns(); }
            input.pending = true;
            final = true;
        }
        if input.pending { dirty = process_input(e, frame, input, final) || dirty; }
    }
    discard_formats(e);
    if !wait_for_saves(e) { return false; }
    sync_services(e);
    true
}
