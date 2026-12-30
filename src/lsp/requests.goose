// Server-to-client requests from helix-term/src/application/handlers/lsp.rs.
namespace svc;

import lsp.commands;
import stdx.uri;

namespace req = lsp_request;
namespace notify = lsp_notification;

var prompt_provider: i64 = 0;
var prompt_id: u8[>..] = [];

fn answer_prompt(choice: const u8[:]) {
    if prompt_provider == 0 { return; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let id, _ = json::parse(prompt_id, parsed, decoded);
    for c in connections {
        if c.client.id == prompt_provider && c.wire.handle > 0 {
            let _ = rpc::reply(c.wire, id, choice);
            break;
        }
    }
    prompt_id.clear();
    prompt_provider = 0;
}

fn show_message(c: Connection, id: json::Node?, params: json::Node?) -> bool {
    var title: u8[>..] = [];
    title.append(rpc::string(params, "message"));
    var action .= rpc::first(json::member(params, "actions"));
    if id != null && action != null && prompt_provider == 0 {
        prompt_provider = c.client.id;
        rpc::value(prompt_id, id);
        begin_menu(title);
        result.dialog = true;
        while action {
            var bytes: u8[>..] = [];
            rpc::value(bytes, action);
            add_item(rpc::string(action, "title"), Item { kind: ItemKind.ServerMessage, provider: c.client.id, .. }, bytes);
            action .= action.next;
        }
        return true;
    }
    if !show_messages { return false; }
    let level = rpc::integer(params, "type");
    if level == 1 { status(title, event::Severity.Error); }
    else if level == 2 { status(title, event::Severity.Warning); }
    else { status(title); }
    false
}

fn register_capabilities(c: Connection, params: json::Node?, enable: bool) {
    var entries .= json::member(params, if enable { "registrations" } else { "unregisterations" });
    if entries == null && !enable { entries .= json::member(params, "unregistrations"); }
    var entry .= rpc::first(entries);
    while entry {
        if rpc::string(entry, "method") == notify::DidChangeWatchedFiles {
            let key = rpc::string(entry, "id");
            if enable { lsp::register(c.files, key, json::member(entry, "registerOptions")); }
            else { lsp::unregister(c.files, key); }
        }
        entry .= entry.next;
    }
}

// A file URI can be valid but unreadable. Acknowledge window/showDocument
// only after the editor has loaded it or handed it to the external opener.
fn document_shown(success: bool) {
    if !result.show_document { return; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let id, _ = json::parse(result.show_id, parsed, decoded);
    for c in connections {
        if c.client.id != result.show_provider || c.wire.handle <= 0 { continue; }
        let answer = if success { "{\"success\":true}" } else { "{\"success\":false}" };
        let _ = rpc::reply(c.wire, id, answer);
        break;
    }
    result.show_document = false;
}

fn show_document(c: Connection, id: json::Node?, params: json::Node?) -> bool {
    let target = rpc::string(params, "uri");
    if uri::scheme(target).len == 0 || contains(target, 0) { return false; }
    let external = rpc::boolean(params, "external");
    if external {
        result.url.append(target);
        event::request_redraw(redraw);
    } else {
        var file: u8[>..] = [];
        if !lsp::decode_uri(target, file) { return false; }
        let selection .= json::member(params, "selection");
        if rpc::nonnull(selection) {
            let loc = lsp::Location { target, lsp::read_range(selection) };
            open_location(location_item(c, loc, file), file);
        }
        if result.path.len == 0 { jump(file, 0, 0); }
    }
    result.show_document = true;
    result.take_focus = rpc::boolean(params, "takeFocus");
    result.external = external;
    result.show_provider = c.client.id;
    rpc::value(result.show_id, id);
    true
}

fn language_request(c: Connection, id: json::Node?, method: const u8[:], params: json::Node?) {
    var reply: u8[>..] = [];
    var error: i64 = 0;
    if method == req::WorkspaceConfiguration { lsp::configuration(c.client, params, reply); }
    else if method == req::WorkspaceFoldersRequest { lsp::workspace_folders(c.client, reply); }
    else if method == req::WorkDoneProgressCreate {
        var token: u8[>..] = [];
        format(token, c.client.id, ":");
        rpc::value(token, json::member(params, "token"));
        let _ = rpc::create_progress(progress, token);
    } else if method == req::ShowMessageRequest {
        if show_message(c, id, params) { return; }
    } else if method == req::ApplyWorkspaceEdit {
        if workspace_edit(c, json::member(params, "edit")) {
            if has_workspace_edits() {
                result.workspace_provider = c.client.id;
                rpc::value(result.workspace_id, id);
                return;
            }
            reply.append("{\"applied\":true}");
        } else {
            reply.append("{\"applied\":false,\"failureReason\":\"Invalid target or stale document version\"");
            if failed_change >= 0 { format(reply, ",\"failedChange\":", failed_change); }
            reply.push('}');
        }
    } else if method == req::RegisterCapability || method == req::UnregisterCapability {
        register_capabilities(c, params, method == req::RegisterCapability);
    } else if method == req::ShowDocument {
        if show_document(c, id, params) { return; }
        reply.append("{\"success\":false}");
    } else if method == req::WorkspaceDiagnosticRefresh {
        if c.client.diagnostic { event::schedule(c.client.all_pulls, rpc::now(), 0); }
    } else if method == req::InlayHintRefreshRequest {
        event::schedule(c.client.refresh, rpc::now(), 25);
    } else if method != req::CodeLensRefresh && method != req::SemanticTokensRefresh {
        error = rpc::METHOD_NOT_FOUND;
        format(reply, "Unsupported client method ", method);
    }
    let _ = rpc::reply(c.wire, id, reply, error);
}

fn language_notification(c: Connection, method: const u8[:], params: json::Node?) {
    if method == notify::PublishDiagnostics && lsp::has_feature(c.client, "diagnostics") {
        receive_diagnostics(c, rpc::string(params, "uri"), rpc::integer(params, "version", -1),
                            "", json::member(params, "diagnostics"));
    } else if method == notify::ShowMessage {
        let _ = show_message(c, null, params);
    } else if method == notify::Progress {
        let value .= json::member(params, "value");
        var token: u8[>..] = [];
        format(token, c.client.id, ":");
        rpc::value(token, json::member(params, "token"));
        var message: u8[>..] = [];
        rpc::update_progress(progress, token, rpc::string(value, "kind"), value, message);
        if show_progress { status(message); }
    }
}
