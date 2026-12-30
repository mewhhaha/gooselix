// helix-term/src/handlers/code_action_hint.rs. The focused view schedules
// an AUTOMATIC query after 200 ms without a selection or revision change.
// Replies share the interactive action filters, but never open the menu.
namespace svc;

import lsp.commands;

struct ActionHint {
    enabled: bool = false, visible: bool = false, found: bool = false,
    version: i64 = -1, start: i64 = -1, end: i64 = -1,
    revision: i64 = -1, context: i64 = 2,
    providers: i64[5] = [0; 5],
    timer: event::Debounce = event::Debounce {},
    waiting: bool = false,
}

var automatic_action = ActionHint {};

fn hint_request(r: rpc::Request) -> bool {
    r.method == lsp_request::CodeActionRequest && r.context > 2
}

fn wait_action_hints(cancel: bool) -> bool {
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = c.wire.pending[i];
            if !hint_request(r) { i++; continue; }
            if !cancel { return true; }
            let _ = rpc::cancel(c.wire, r.id);
        }
    }
    false
}

fn action_hint(enabled: bool) -> bool {
    if !enabled && automatic_action.enabled {
        let _ = wait_action_hints(true);
        automatic_action = ActionHint {};
    }
    automatic_action.enabled = enabled;
    return enabled && automatic_action.visible && automatic_action.start == focus_start &&
           automatic_action.end == focus_end && automatic_action.version == buffer.version;
}

fn receive_action_hint(r: rpc::Request, items: json::Node?) {
    if !automatic_action.waiting || r.context != automatic_action.context { return; }
    var item .= rpc::first(items);
    while item {
        if !rpc::nonnull(json::member(item, "disabled")) {
            automatic_action.found = true;
            return;
        }
        item .= item.next;
    }
}

fn poll_action_hints() {
    if !automatic_action.enabled { return; }
    let now = rpc::now();
    var servers: i64[5] = [0; 5];
    if lsp_enabled && foreground >= 0 {
        for c, i in connections {
            if c.client.focused && c.client.initialized { servers[i] = c.client.id; }
        }
    }
    let moved = automatic_action.version != buffer.version || automatic_action.start != focus_start ||
                automatic_action.end != focus_end || automatic_action.providers != servers;
    if moved || automatic_action.revision != report_revision {
        if automatic_action.waiting { let _ = wait_action_hints(true); }
        automatic_action.waiting = false;
        automatic_action.context++;
        automatic_action.found = false;
        automatic_action.start = focus_start;
        automatic_action.end = focus_end;
        automatic_action.version = buffer.version;
        automatic_action.providers = servers;
        automatic_action.revision = report_revision;
        if moved && automatic_action.visible {
            automatic_action.visible = false;
            event::request_redraw(redraw);
        }
        event::schedule(automatic_action.timer, now, 200);
        return;
    }
    if automatic_action.waiting {
        if wait_action_hints(false) { return; }
        automatic_action.waiting = false;
        if automatic_action.visible != automatic_action.found {
            automatic_action.visible = automatic_action.found;
            event::request_redraw(redraw);
        }
    }
    if !event::due(automatic_action.timer, now) || focus_start < 0 || focus_end > buffer.text.len { return; }
    let method = lsp_request::CodeActionRequest;
    for c, i in connections {
        if servers[i] <= 0 || !lsp::supports(c.client, method) { continue; }
        var params: u8[>..] = [];
        request_params(c, method, "", focus_cursor, focus_start, focus_end, params, true);
        send_changes(c);
        let meta = rpc::Request { version: buffer.version, cursor: focus_cursor, context: automatic_action.context, .. };
        if rpc::request(c.wire, method, params, meta) > 0 { automatic_action.waiting = true; }
    }
}
