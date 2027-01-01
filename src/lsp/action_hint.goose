// helix-term/src/handlers/code_action_hint.rs. A change queues an AUTOMATIC
// query for its split and restarts the shared delay of 200 ms. Replies share
// the interactive action filters, but never open the menu.
namespace svc;

import lsp.commands;
import lsp.reports;
import lsp.view_events;
import lsp_types.responses;

// Interactive requests use contexts up to 2.
var hint_request_id = 2;

fn hint_request(r: rpc::Request) -> bool {
    r.method == lsp_request::CodeActionRequest && r.context > 2
}

fn hint_pending(request: i64, cancel: bool) -> bool {
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            if !hint_request(r) || r.context != request { i++; continue; }
            if !cancel { return true; }
            let _ = rpc::cancel(c.wire, r.id);
        }
    }
    false
}

fn action_hint(enabled: bool) -> bool {
    let at = view_cursor(foreground, focus_view);
    if enabled != hints_enabled {
        hints_enabled = enabled;
        if enabled && at >= 0 { queue_hint(view_cursors[at]); }
        if !enabled { for &v in view_cursors { v.hint = false; v.actions = false; } }
    }
    enabled && at >= 0 && view_cursors[at].actions
}

fn clear_action_hints(server: i64) {
    for &v in view_cursors {
        if pull_slot(v.document, server) >= 0 { show_actions(v, false); }
    }
}

fn receive_action_hint(r: rpc::Request, items: json::WireNode?) {
    var item .= rpc::first(items);
    var found = false;
    while item {
        // One malformed action fails the server's whole answer.
        if !lsp::code_action(item) { return; }
        found = found || !rpc::nonnull(json::member(item, "disabled"));
        item .= item.next;
    }
    if !found { return; }
    for &v in view_cursors { if v.request == r.context { v.found = true; } }
}

fn request_action_hint(v: ViewCursor&) {
    let index = v.document;
    let doc = documents[index];
    let previous = v.request;
    v.request = 0;
    for c in connections {
        let slot = pull_slot(index, c.client.id);
        if slot < 0 || !lsp::supports_document(c.client, lsp_request::CodeActionRequest,
                                               providers(doc)[slot].features) { continue; }
        var starts: i64[>..] = [];
        let snapshot = document_snapshot(index, c.client.encoding, starts);
        let end = min(v.end, snapshot.text.len);
        let start = min(v.start, end);
        var params: u8[>..] = [];
        lsp::text_document(params, stored(doc.uri));
        params.append("},\"range\":");
        lsp::write_range(params, lsp::range_to_lsp_range(snapshot, hx::range(start, end)));
        params.append(",\"context\":{\"triggerKind\":2,\"diagnostics\":[");
        diagnostic_context(stored(doc.file), snapshot, start, end, params);
        params.append("]}}");
        if index == foreground { send_changes(c); }
        if v.request == 0 {
            let _ = hint_pending(previous, true);
            hint_request_id++;
            v.request = hint_request_id;
            v.found = false;
        }
        let meta = rpc::Request { version: doc.version, context: v.request, target: index, .. };
        let _ = rpc::request(c.wire, lsp_request::CodeActionRequest, params, meta);
    }
    if v.request == 0 { v.request = previous; show_actions(v, false); }
}

fn poll_action_hints() {
    if !hints_enabled { return; }
    for &v in view_cursors {
        if v.request == 0 || hint_pending(v.request, false) { continue; }
        v.request = 0;
        show_actions(v, v.found);
    }
    if !event::due(hint_timer, rpc::now()) { return; }
    for &v in view_cursors {
        if !v.hint { continue; }
        v.hint = false;
        request_action_hint(v);
    }
}
