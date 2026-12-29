// helix-term/src/application/handlers/lsp.rs. Each message is parsed into
// a scratch arena. Any value held after dispatch is copied by the recipient.
namespace svc;

import lsp.requests;
import lsp_types.signature_help;

namespace req = lsp_request;

fn pull_diagnostics(c: Connection, value: json::Node?) {
    if rpc::string(value, "kind") == "full" {
        receive_diagnostics(c, buffer.uri, buffer.version, c.client.identifier, json::member(value, "items"));
    }
    var related .= rpc::first(json::member(value, "relatedDocuments"));
    while related {
        if rpc::string(related, "kind") == "full" {
            receive_diagnostics(c, related.key, -1, c.client.identifier, json::member(related, "items"));
        }
        related .= related.next;
    }
}

fn language_response(c: Connection, r: rpc::Request, value: json::Node?) {
    if r.id == 0 || (r.version >= 0 && r.version != buffer.version) { return; }
    if r.generation > 0 { collect(c, r, value); return; }
    let method = r.method;
    if method == req::Initialize {
        if !lsp::initialized(c.client, c.wire, value) { c.wire.failed = true; return; }
        open_document(c);
        event::schedule(c.client.refresh, rpc::now(), 25);
    } else if method == req::GotoDefinition || method == req::GotoDeclaration ||
              method == req::GotoImplementation || method == req::GotoTypeDefinition ||
              method == req::References {
        goto_locations(c, value);
    } else if method == req::DocumentHighlightRequest {
        select_references(c, value, r.cursor);
    } else if method == req::HoverRequest || method == req::SignatureHelpRequest {
        var text: u8[>..] = [];
        if method == req::HoverRequest { lsp::hover(value, text); }
        else { lsp::signature_help(value, text); }
        if text.len > 0 { show(if method == req::HoverRequest { "Hover" } else { "Signature help" }, text); }
        else { status("No documentation available"); }
    } else if method == req::DocumentSymbolRequest || method == req::WorkspaceSymbolRequest {
        symbol_picker(c, value, method == req::WorkspaceSymbolRequest);
    } else if method == req::PrepareRenameRequest {
        prepared(c, value);
    } else if method == req::Rename {
        if rpc::nonnull(value) && !workspace_edit(c, value) { status("Unable to rename symbol", event::Severity.Error); }
    } else if method == req::Formatting || method == req::RangeFormatting {
        if rpc::nonnull(value) && !document_edits(c, buffer.uri, r.version, value) {
            status("Failed to apply formatting edits", event::Severity.Error);
        }
    } else if method == req::Completion {
        complete(value, r.cursor, r.context == 1, c.client.id);
    } else if method == req::ResolveCompletionItem {
        buffer.encoding = c.client.encoding;
        apply_completion(value, r.cursor);
    } else if method == req::CodeActionRequest {
        action_picker(c, value);
    } else if method == req::CodeActionResolveRequest {
        perform_action(c, value);
    } else if method == req::DocumentDiagnosticRequest {
        pull_diagnostics(c, value);
    } else if method == req::DocumentLinkRequest {
        receive_links(c, value);
    } else if method == req::DocumentLinkResolve {
        open_link(rpc::string(value, "target"), r.context);
    } else if method == req::DocumentColor {
        lsp::document_colors(current_document(c), value, c.client.id, colors);
        event::request_redraw(redraw);
    } else if method == req::InlayHintRequest && inlay_hints {
        lsp::inlay_hints(current_document(c), value, c.client.id, hints);
        event::request_redraw(redraw);
    } else if method == req::ExecuteCommand {
        let message = rpc::text(value);
        if message.len > 0 { status(message); }
    }
}

fn language_error(c: Connection, r: rpc::Request, error: json::Node?) {
    if r.id == 0 || (r.version >= 0 && r.version != buffer.version) { return; }
    if r.generation > 0 { collect(c, r, null); return; }
    if r.method == req::Initialize { c.wire.failed = true; }
    if r.method == req::Completion { complete(null, r.cursor, r.context == 1); }
    let code = rpc::integer(error, "code");
    if code == lsp_errors::REQUEST_CANCELLED || code == lsp_errors::CONTENT_MODIFIED ||
       code == lsp_errors::SERVER_CANCELLED { return; }
    var message: u8[>..] = [];
    format(message, c.client.name, ": ", rpc::string(error, "message"));
    status(message, event::Severity.Error);
}

fn dispatch(c: Connection, bytes: const u8[:]) {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(bytes, parsed, decoded);
    guard root else {
        let _ = rpc::reply(c.wire, null, "Parse error", rpc::PARSE_ERROR);
        return;
    }
    let kind = rpc::classify(root);
    let id .= json::member(root, "id");
    if kind == rpc::Kind.Success || kind == rpc::Kind.Failure {
        let r = rpc::take_request(c.wire, rpc::number(id));
        if kind == rpc::Kind.Success { language_response(c, r, json::member(root, "result")); }
        else { language_error(c, r, json::member(root, "error")); }
    } else {
        let method = rpc::string(root, "method");
        let params .= json::member(root, "params");
        if kind == rpc::Kind.Notification { language_notification(c, method, params); }
        else if kind == rpc::Kind.Request { language_request(c, id, method, params); }
        else { let _ = rpc::reply(c.wire, id, "Invalid request", rpc::INVALID_REQUEST); }
    }
}

fn poll_connection(c: Connection) {
    if c.wire.handle <= 0 { return; }
    let now = rpc::now();
    if event::due(c.client.changed, now) { send_changes(c); }
    if event::due(c.client.refresh, now) { refresh(c); }
    let expired = rpc::expire(c.wire, now, true);
    if expired.id > 0 {
        if expired.method == req::Initialize { c.wire.failed = true; }
        if expired.generation > 0 { collect(c, expired, null); }
        var message: u8[>..] = [];
        format(message, c.client.name, ": request timed out: ", expired.method);
        status(message, event::Severity.Warning);
    }
    let _ = rpc::flush(c.wire);
    var bytes: u8[>..] = [];
    for _ in 32 {
        if busy() || !rpc::receive(c.wire, bytes) { break; }
        dispatch(c, bytes);
    }
    if c.wire.failed || c.wire.eof {
        var message: u8[>..] = [];
        format(message, c.client.name, ": language server exited");
        status(message, event::Severity.Warning);
        remove_diagnostics(c.client.id);
        clear_links(c.client.id);
        lsp::remove_hints(hints, c.client.id);
        lsp::shutdown(c.client, c.wire);
    } else if rpc::queued(c.wire) { let _ = rpc::flush(c.wire); }
}

fn language_item(item: Item, bytes: const u8[:]) -> bool {
    if item.kind == ItemKind.Jump || item.kind == ItemKind.Symbol { open_location(item, bytes); return true; }
    if item.kind == ItemKind.ServerMessage { answer_prompt(bytes); return true; }
    if item.kind == ItemKind.Completion && item.row != 0 { local_completion(item, bytes); return true; }
    if item.kind != ItemKind.Completion && item.kind != ItemKind.CodeAction && item.kind != ItemKind.Execute {
        return false;
    }
    for c in connections {
        if c.client.id != item.provider || !c.client.initialized { continue; }
        if item.kind == ItemKind.Execute { execute(c, bytes, null); return true; }
        var parsed: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let value, _ = json::parse(bytes, parsed, decoded);
        guard value else { return true; }
        let meta = rpc::Request { cursor: item.index, version: buffer.version, .. };
        let data = rpc::nonnull(json::member(value, "data"));
        if item.kind == ItemKind.Completion {
            if data && c.client.resolve_completion {
                let _ = rpc::request(c.wire, req::ResolveCompletionItem, bytes, meta);
            } else {
                buffer.encoding = c.client.encoding;
                apply_completion(value, item.index);
            }
        } else if data && c.client.resolve_action && !rpc::nonnull(json::member(value, "edit")) {
            let _ = rpc::request(c.wire, req::CodeActionResolveRequest, bytes, meta);
        } else { perform_action(c, value); }
        return true;
    }
    status("Language server is no longer available");
    true
}
