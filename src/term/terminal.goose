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
import term.input;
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

fn pixel_terminal() -> bool {
    var value: u8[>..] = [];
    if env("TMUX", value) || env("STY", value) || env("ZELLIJ", value) { return false; }
    value.clear();
    if env("TERM", value) && (value == "xterm-kitty" || value == "xterm-ghostty") { return true; }
    value.clear();
    return env("TERM_PROGRAM", value) && (value == "ghostty" || value == "kitty");
}

fn is_terminal(fd: i64) -> bool {
    var buf: u8[36] = [0;36];
    return unix::hx_tty(buf[..], fd, 0x5401) == 0;
}

fn geometry(e: Editor&, tty: Terminal&) {
    var size: u8[8] = [0;8];
    if unix::hx_tty(size[..], tty.output, 0x5413) < 0 { return; }
    let rows = path::number(size, 0, 2);
    let cols = path::number(size, 2, 2);
    if cols > 0 && rows > 0 {
        tty.cols = cols;
        tty.rows = rows;
        if tty.pixels {
            e.config.view.cell_width = path::number(size, 4, 2)/cols;
            e.config.view.cell_height = path::number(size, 6, 2)/rows;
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
    return unix::write_all(tty.output, seq);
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

fn source_at(e: const Editor&, f: const tui::Frame&, view: i64, x: i64, y: i64,
             use_frame: bool) -> i64 {
    let node = e.tree.nodes[view];
    let doc = e.docs[node.doc];
    let text = if e.doc == node.doc { active_text(e)[..] } else { stored_text(doc) };
    if use_frame {
        if tui::virtual_row(f, x, y) { return -1; }
        let source = tui::source_byte(f, x, y);
        if source >= 0 { return min(source, text.len); }
    }
    let opts = display_options(e.config, doc);
    let col = max(0, x-node.area.x-node.vp.gutter)+node.vp.left;
    return tui::viewport_line(text, node.vp, opts, y-node.area.y, col, [], false, true);
}

// commands::scroll with sync_cursor=false. Keep the primary where it
// is until the configured scrolloff would push it out of the viewport.
fn scroll_range(text: const u8[:], vp: tui::Viewport&, opts: const tui::Options&,
                amount: i64, forward: bool, current: hx::Range, extend: bool) -> hx::Range {
    tui::scroll_rows(text, vp, opts, if forward { amount } else { -amount });
    let height = max(1, vp.height);
    let off = min(opts.scrolloff, (height-1)/2);
    let edge = if forward { off } else { height-off-1 };
    let head = tui::scroll_boundary(text, vp, opts, edge, forward);
    let at = hx::cursor(text, current);
    if (forward && head <= at) || (!forward && head >= at) { return current; }
    hx::range(if extend { current.anchor } else { head }, head)
}

// A wheel event targets the pane under the pointer. The Rust editor
// temporarily changes tree.focus. Update the stored pane directly here
// so the active document, mode, undo group and buffer history stay put.
fn scroll_inactive(e: Editor&, view: i64, amount: i64, forward: bool) {
    let node = e.tree.nodes[view];
    let doc = e.docs[node.doc];
    let opts = display_options(e.config, doc);
    var index = state_index(e, view, node.doc);
    if index < 0 {
        index = e.views.len;
        e.views.push(ViewState { view: view, doc: node.doc, .. });
        store_selection(e.views[index], [hx::point(0)], 0);
    }
    let text = if e.doc == node.doc { active_text(e)[..] } else { stored_text(doc) };
    let vp .= e.tree.nodes[view].vp;
    tui::measure_viewport(text, vp, opts, node.area);
    let state .= e.views[index];
    let current = stored_ranges(state)[state.primary];
    let moved = scroll_range(text, vp, opts, amount, forward, current, e.mode == Mode.Select);
    state.vp = vp;
    if moved == current { return; }
    var ranges: hx::Range[>..] = [];
    ranges.append(stored_ranges(state));
    var primary = state.primary;
    ranges[primary] = moved;
    hx::ensure_invariants(text, ranges, primary);
    store_selection(state, ranges, primary);
}

fn mouse_release(e: Editor&, text: const u8[:], r: hx::Range) -> bool {
    if !e.config.middle_click_paste { return false; }
    // Any release yanks an extended selection, including one after a
    // click in the gutter. Only a click in Select mode compares it with
    // the range that click made.
    let changed = if e.mouse_down.anchor >= 0 {
        e.mouse_down.anchor != r.anchor || e.mouse_down.head != r.head
    } else { hx::next_char(text, hx::lo(r)) < hx::hi(r) };
    e.mouse_down = hx::point(-1);
    if changed {
        let name = e.config.mouse_yank;
        var values = reg::Values {};
        reg::add(values, hx::fragment(text, r));
        if write_register(e, name, values) {
            var status: u8[>..] = [];
            status.append("yanked primary selection to register ");
            push_utf8(status, name);
            message(e, status);
        }
    }
    changed
}

// A completion preview is a temporary document. Pointer motion can
// address the inserted bytes, but a cancel must restore the real pane's
// selection and viewport without recording edits or notifying the LSP.
fn preview_pointer(e: Editor&, f: tui::Frame&, event: tui::MouseEvent) -> bool {
    if !e.completion || !f.provisional || !f.completion_visible || f.completion_index < 0 ||
       f.completion_index != e.completion_selected || f.provisional_revision != e.docs[e.doc].revision {
        return false;
    }
    let ranges .= f.provisional_ranges;
    let primary .= f.provisional_primary;
    let text = f.provisional_text[..];
    if event.mouse == (tui::Mouse.Up { tui::Button.Left }) {
        let _ = mouse_release(e, text, ranges[primary]);
        return true;
    }
    let view = tui::view_at(e.tree, event.x, event.y);
    if view == 0 || view != e.tree.focus { return false; }
    let a = e.tree.nodes[view].area;
    let vp .= f.provisional_view;
    if event.x < a.x+vp.gutter || event.y >= tui::bottom(a)-1 { return false; }
    var opts = display_options(e.config, e.docs[e.doc]);
    opts.revision = vp.cache.revision;
    let scroll, forward = wheel(event);
    if scroll { ranges[primary] = scroll_range(text, vp, opts, wheel_lines(e), forward, ranges[primary], false); }
    else {
        let press = event.mouse == (tui::Mouse.Down { tui::Button.Left });
        let drag = event.mouse == (tui::Mouse.Drag { tui::Button.Left });
        if !press && !drag && event.mouse != (tui::Mouse.Up { tui::Button.Right }) { return false; }
        if tui::virtual_row(f, event.x, event.y) { return true; }
        let pos = tui::viewport_line(text, vp, opts, event.y-a.y, event.x-a.x-vp.gutter+vp.left, [], false, true);
        if pos < 0 { return true; }
        if drag { ranges[primary] = hx::put_cursor(text, ranges[primary], pos, true); }
        else {
            if !press || !event.alt { ranges.clear(); }
            ranges.push(hx::point(pos));
            primary = ranges.len-1;
        }
    }
    hx::ensure_invariants(text, ranges, primary);
    f.provisional_mouse = true;
    e.follow = true;
    true
}

// Whether the event turns the wheel, and whether it does so downwards.
fn wheel(event: tui::MouseEvent) -> bool, bool {
    match event.mouse {
        Scroll s => { return s.toward == tui::Direction.Up || s.toward == tui::Direction.Down, s.toward == tui::Direction.Down; },
        _ => { return false, false; },
    }
}

fn wheel_lines(e: const Editor&) -> i64 { abs(clamp(e.config.scroll_lines, -2147483647, 2147483647)) }

// Returns false for an event that EditorView ignores. The frame then stays
// as it is, with an old status message, until the next event draws it.
fn mouse_event(e: Editor&, f: tui::Frame&, key: const u8[:]) -> bool {
    if e.ask_trust || question_on_top(e) { return true; }
    let event, ok = tui::parse_mouse(key);
    if !ok { return false; }
    let press = match event.mouse { Down => true, _ => false };
    let turned, down = wheel(event);
    if press { svc::cancel_local_completion(); }
    if e.service_dialog {
        // The untitled code action menu is a popup. A click dismisses
        // it, then continues to the underlying view.
        if press { hide_picker(e); svc::dismiss(); }
        else if (match event.mouse { Scroll => false, _ => true }) { return true; }
    }
    if popup_on_top(e) {
        let persistent = persistent_popup(e) || e.popup_kind == tui::PopupKind.Signature;
        if press && !persistent { e.popup.clear(); }
        else if turned && tui::inside(f.popup_area, event.x, event.y) {
            e.popup_offset = if down { e.popup_offset+1 } else { max(0, e.popup_offset-1) };
            return true;
        }
    }
    // Picker and Prompt consume mouse events. The completion menu is
    // part of the editor view and forwards its pointer events to it.
    if (picking(e) && !e.service_dialog) || prompting(e) { return true; }
    if event.mouse != tui::Mouse.Move {
        svc::defer_inlays(e.config.idle_timeout);
        cancel_pending(e);
    }
    if preview_pointer(e, f, event) { return true; }
    if e.completion && e.menu_ranges.len == 0 {
        e.menu_ranges.append(e.ranges);
        e.menu_primary = e.primary;
    }
    match event.mouse {
        Scroll => turned && turn_wheel(e, event, down),
        Up u => match u.button {
            Left => mouse_release(e, active_text(e), e.ranges[e.primary]),
            Middle => e.config.middle_click_paste && (if event.alt { replace_with_mouse(e) } else { click(e, f, event) }),
            Right => click(e, f, event),
        },
        Down d => d.button == tui::Button.Left && click(e, f, event),
        Drag d => d.button == tui::Button.Left && click(e, f, event),
        Move => false,
    }
}

fn replace_with_mouse(e: Editor&) -> bool {
    let revision = e.revision;
    paste_register(e, e.config.mouse_yank, Paste.Replace, 1);
    e.follow = e.revision != revision;
    true
}

fn in_gutter(node: const tui::Node&, x: i64) -> bool { x < node.area.x+node.vp.gutter }
fn in_status(node: const tui::Node&, y: i64) -> bool { y+1 >= node.area.y+node.area.height }

fn turn_wheel(e: Editor&, event: tui::MouseEvent, down: bool) -> bool {
    let view = tui::view_at(e.tree, event.x, event.y);
    if view == 0 { return false; }
    let node .= e.tree.nodes[view];
    if in_gutter(node, event.x) || in_status(node, event.y) { return false; }
    if view == e.tree.focus {
        let opts = display_options(e.config, e.docs[e.doc]);
        tui::measure_viewport(active_text(e), node.vp, opts, node.area);
        e.ranges[e.primary] = scroll_range(active_text(e), node.vp, opts, wheel_lines(e), down, e.ranges[e.primary],
                                           e.mode == Mode.Select);
        normalize(e);
    } else { scroll_inactive(e, view, wheel_lines(e), down); }
    e.follow = true;
    ensure_cursor(e);
    true
}

// A press or drag of the left button, or a release of another one.
fn click(e: Editor&, f: tui::Frame&, event: tui::MouseEvent) -> bool {
    let view = tui::view_at(e.tree, event.x, event.y);
    if view == 0 { return false; }
    let node = e.tree.nodes[view];
    let margin = in_gutter(node, event.x) || in_status(node, event.y);
    let left = event.mouse == (tui::Mouse.Down { tui::Button.Left });
    let right = event.mouse == (tui::Mouse.Up { tui::Button.Right });
    let middle = event.mouse == (tui::Mouse.Up { tui::Button.Middle });
    let drag = event.mouse == (tui::Mouse.Drag { tui::Button.Left });
    if margin && (middle || drag) { return false; }
    if drag && view != e.tree.focus { return false; }
    // Resolve the original left hit before focus adjusts an inactive
    // pane's scroll margins. Virtual-only rows have no selection target.
    // The Rust gutter fallback and right release both resolve after focus.
    let column = if right && margin { node.area.x } else { event.x };
    // The menu belongs to the pane that the click leaves. As in Helix, the
    // text of a previewed suggestion stays there.
    let revision = e.revision;
    if e.completion && view != e.tree.focus {
        if e.completion_selected >= 0 { commit_completion(e); } else { dismiss_completion(e); }
    }
    let drawn = e.revision == revision || node.doc != e.doc;
    var pos = source_at(e, f, view, column, event.y, drawn && !margin);
    if pos < 0 && !left && !right { return false; }
    let fallback = margin || (left && pos < 0);
    let focused = e.tree.focus != view;
    if focused {
        let index = state_index(e, view, node.doc);
        if index >= 0 { e.views[index].vp = node.vp; }
        focus(e, view);
        if !middle { ensure_cursor(e); }
        if right || fallback { pos = source_at(e, f, view, column, event.y, false); }
    }
    if pos < 0 { return right || focused; }
    if fallback {
        if left && e.docs[e.doc].path.len == 0 { return focused; }
        if left {
            sync_services(e);
            dap::toggle_breakpoint(pos);
        } else {
            select(e, hx::point(pos));
            let text = if event.alt { dap::BreakpointText.LogMessage } else { dap::BreakpointText.Condition };
            invoke_service(e, svc::Command.Debug { dap::Command.PrepareBreakpoint { text } }, "");
            e.follow = true;
            ensure_cursor(e);
        }
        return true;
    }
    if left {
        if e.mode == Mode.Insert { checkpoint(e); }
        if event.alt {
            e.ranges.push(hx::point(pos));
            e.primary = e.ranges.len-1;
            normalize(e);
        } else if e.mode == Mode.Select {
            select(e, hx::put_cursor(active_text(e), e.ranges[e.primary], pos, true));
            e.mouse_down = e.ranges[e.primary];
        } else { select(e, hx::point(pos)); }
    } else if drag {
        e.ranges[e.primary] = hx::put_cursor(active_text(e), e.ranges[e.primary], pos, true);
        normalize(e);
    } else if right {
        select(e, hx::point(pos));
    } else {
        select(e, hx::point(pos));
        if focused { ensure_cursor(e); }
        // A paste with the mouse does not scroll to its cursor. The next key does.
        paste_register(e, e.config.mouse_yank, Paste.Before, 1);
        e.follow = false;
        return true;
    }
    e.follow = true;
    ensure_cursor(e);
    true
}

// Popup geometry and picker page sizes depend on the preceding render.
fn can_batch_terminal_keys(e: const Editor&) -> bool {
    !e.ask_trust && !e.service_dialog && !e.completion && svc::questions.len == 0 &&
    !prompting(e) && !picking(e) && e.popup.len == 0
}

// How long the start of a report waits for its rest. Nobody types that fast.
const PREFIX_NS = 20000000;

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
            dispatch(e, key, input.decoder.shifted_char);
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

fn interactive(e: Editor&) -> bool {
    var tty = Terminal { mouse: e.config.mouse, pixels: pixel_terminal(), .. };
    if !is_terminal(0) || !is_terminal(1) {
        let fd = unix::hx_tty_open();
        if fd < 0 { fail(e, "No controlling terminal. Use --headless for noninteractive input."); return false; }
        tty.input = fd;
        tty.output = fd;
    }
    var frame = tui::Frame {};
    clipboard::tty = tty.output;
    defer {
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
    if unix::hx_tty(tty.original[..], tty.input, 0x5401) < 0 { fail(e, "Unable to read terminal settings"); return false; }
    tty.signals = unix::hx_signals(1);
    if tty.signals < 0 || !raw(tty, e.config.view.kitty_keyboard_protocol) {
        fail(e, "Unable to initialize terminal");
        return false;
    }
    geometry(e, tty);
    e.async_writes = true;
    ts::interactive = true;
    sync_services(e);
    svc::defer_inlays(e.config.idle_timeout);
    var out: u8[>..] = [];
    var input = TerminalEvents {};
    var waits: i64[>..] = [];
    var buf: u8[32768] = [0;32768];
    var signal: u8[128] = [0;128];
    var dirty = true;
    var last_byte = 0;
    var escaped_at = 0;
    while !e.quit {
        if e.suspended {
            if e.service_active {
                svc::suspend_git();
                svc::suspend_tags();
                svc::stop_word_index();
                svc::cancel_local_completion();
            }
            restore(tty, frame);
            let _ = unix::hx_suspend();
            if !raw(tty, e.config.view.kitty_keyboard_protocol) {
                fail(e, "Unable to restore terminal");
                return false;
            }
            geometry(e, tty);
            e.suspended = false;
            dirty = true;
        }
        if write_tick(e) { sync_services(e); dirty = true; }
        if service_tick(e) { dirty = true; }
        if shell_tick(e) { dirty = true; }
        if pick::preview_tick() { e.preview_index = -1; dirty = true; }
        if picker_tick(e) { uncover(e); sync_services(e); dirty = true; }
        if auto_save(e, false) { sync_services(e); dirty = true; }
        // Drain queued keys first. A newer pattern can supersede an
        // expensive preview without exposing a partial selection.
        if !dirty && !input.pending && pending_regex(e) {
            dirty = regex_preview_tick(e, clock_ns()+REGEX_SLICE_NS);
        }
        if tui::diagnostic_timeout(frame) == 0 || tui::probes_expired() { dirty = true; }
        if ts::replies_arrived() || (ts::frame.pending && tui::lexer_due(frame, false)) { dirty = true; }
        if dirty || e.redraw {
            if !present_frame(e, tty, frame, out) { return false; }
            dirty = false;
        } else if tui::animation_timeout(frame) == 0 {
            out.clear();
            tui::animate(frame, out);
            if !unix::write_all(tty.output, out) { return false; }
        }
        // A slow read can split the opening marker of a paste, a Kitty
        // key report or a single character. Only time out ambiguous keys.
        let escape = !input.pending && tui::escape_timeout(input.bytes);
        let wait = if input.bytes == "\x1b_" { PREFIX_NS } else { 0 };
        var timeout = if escape { max(0, (wait-(clock_ns()-last_byte))/1000000) } else { 40 };
        timeout = save_timeout(e, timeout);
        timeout = completion_wait(e, timeout);
        timeout = svc::transport_timeout(timeout);
        timeout = svc::inlay_timeout(timeout);
        if e.preparing.len > 0 || e.writes.len > 0 || svc::git_pending() || svc::local_completion_pending() || shell::running() { timeout = min(timeout, 5); }
        if ts::frame.pending { timeout = min(timeout, if ts::frame.postponed { 0 } else { 2 }); }
        if pending_regex(e) { timeout = 0; }
        timeout = picker_timeout(e, timeout);
        let preview_ms = pick::preview_timeout();
        if preview_ms >= 0 { timeout = min(timeout, preview_ms); }
        let diagnostics = tui::diagnostic_timeout(frame);
        if diagnostics >= 0 { timeout = min(timeout, diagnostics); }
        let tick = tui::animation_timeout(frame);
        if tick >= 0 { timeout = min(timeout, tick); }
        let worker = if path_work::worker.socket >= 0 { path_work::worker.socket } else { search_socket(e) };
        waits.clear();
        for fd in [tty.input, tty.signals, worker] { waits.push(unix::poll_item(fd, unix::POLL_IN)); }
        svc::watch_servers(waits);
        dap::watch_adapters(waits);
        let ready = unix::hx_poll_all(waits, if input.pending { 0 } else { timeout });
        if ready < 0 { fail(e, "Input polling failed"); return false; }
        if unix::poll_hit(waits[1]) && unix::hx_read(signal[..], tty.signals) == 128 {
            let code = path::number(signal, 0, 4);
            if code == 28 || code == 18 { geometry(e, tty); dirty = true; }
            else if code == 20 { e.suspended = true; continue; }
            else if code == 10 {
                refresh_config(e);
                sync_services(e);
                dirty = true;
            }
            // SIGINT and SIGTERM end the session like :quit-all!. Rust has no
            // handler for SIGHUP, which ends it with the signal's own status.
            else {
                e.quit = true;
                if code == 1 { e.exit_code = 129; }
                break;
            }
            // A resize, resume, or config reload can move panes and their
            // hit targets. Present that layout before dispatching queued
            // events, then consume them in this same poll iteration even
            // if more resize notifications are waiting.
            if dirty && (input.pending || unix::poll_hit(waits[0])) {
                if !present_frame(e, tty, frame, out) { return false; }
                dirty = false;
            }
        }
        var final = false;
        if !input.pending && unix::poll_hit(waits[0]) {
            let n = unix::hx_read(buf[..], tty.input);
            if n <= 0 { break; }
            // The Escape key before it was the start of a report after all.
            if clock_ns()-escaped_at < PREFIX_NS && begins_report(buf[0]) { input.bytes.push(27); }
            input.bytes.append(buf[..n]);
            input.pending = true;
            last_byte = clock_ns();
        } else if escape && clock_ns()-last_byte >= wait {
            if wait == 0 { escaped_at = clock_ns(); }
            input.pending = true;
            final = true;
        }
        if input.pending { dirty = process_input(e, frame, input, final) || dirty; }
    }
    discard_formats(e);
    if !wait_for_saves(e) { return false; }
    sync_services(e);
    return true;
}
