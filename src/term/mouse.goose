// The mouse events of EditorView in helix-term/src/ui/editor.rs.
namespace editor;
import core.graphemes;
import core.position;
import core.selection;
import dap.breakpoints;
import lsp.result;
import term.application;
import term.application.handlers;
import term.commands.edit;
import term.commands.movement;
import term.picker;
import term.ui.formatter;
import view.document;
import view.editor;
import view.graphics;
import view.input;
import view.register;
import view.sync;
import view.tree;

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
