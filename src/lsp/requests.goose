// Server-to-client requests from helix-term/src/application/handlers/lsp.rs.
namespace svc;

import lsp.commands;
import lsp_types.window;
import stdx.uri;

namespace req = lsp_request;
namespace notify = lsp_notification;

// helix-term/src/ui/select.rs. Like the layers of the fork's compositor, a
// newer window/showMessageRequest covers the older ones, which come back once
// it has an answer. A picker, prompt or popup that opens later covers it too.
struct Question {
    provider: i64, id: svc_pool::Span = svc_pool::Span {}, params: svc_pool::Span = svc_pool::Span {},
    choice: i64 = 0, count: i64 = 0, above_menu: bool = true, above_popup: bool = true,
}
var questions: Question[>..] = [];

// The message and the first line of each title, with the action's JSON.
fn read_question(question: Question, message: u8[>..]&, options: u8[>..]&, answer: u8[>..]&) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let params, _ = json::parse(svc_pool::bytes(question.params), parsed, decoded);
    message.append(rpc::text(rpc::field(params, "message", 1)));
    var action .= rpc::first(rpc::field(params, "actions", 2));
    var index = 0;
    while action {
        if index > 0 { options.push('\n'); }
        let title, _, _ = split_once(rpc::string(action, "title"), '\n');
        write_label(options, title);
        if title.len == 0 { options.push(' '); }
        if index == question.choice { rpc::value(answer, action); }
        index++;
        action .= action.next;
    }
}

fn answer_question(accept: bool) {
    let last .= questions[questions.len - 1];
    var message: u8[>..] = [];
    var options: u8[>..] = [];
    var choice: u8[>..] = [];
    if accept { read_question(last, message, options, choice); }
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let id, _ = json::parse(svc_pool::bytes(last.id), parsed, decoded);
    for c in connections {
        if c.client.id == last.provider && c.wire.handle > 0 {
            let _ = rpc::reply(c.wire, id, choice);
            break;
        }
    }
    svc_pool::clear(last.id);
    svc_pool::clear(last.params);
    let _ = questions.pop();
    event::request_redraw(redraw);
}

fn cover_questions(menu: bool, popup: bool) {
    for &question in questions {
        if menu { question.above_menu = false; }
        if popup { question.above_popup = false; }
    }
}

fn show_message(c: Connection, id: json::WireNode?, params: json::WireNode?) -> bool {
    var action .= rpc::first(rpc::field(params, "actions", 2));
    if id != null && action != null {
        var question = Question { provider: c.client.id, .. };
        while action { question.count++; action .= action.next; }
        var bytes: u8[>..] = [];
        rpc::value(bytes, id);
        svc_pool::set(question.id, bytes);
        bytes.clear();
        rpc::value(bytes, params);
        svc_pool::set(question.params, bytes);
        questions.push(question);
        event::request_redraw(redraw);
        return true;
    }
    if !show_messages { return false; }
    let title = rpc::text(rpc::field(params, "message", 1));
    let level = rpc::number(rpc::field(params, "type", 0));
    if level == 1 { status(title, event::Severity.Error); }
    else if level == 2 { status(title, event::Severity.Warning); }
    else { status(title); }
    false
}

fn register_capabilities(c: Connection, params: json::WireNode?, enable: bool) -> bool {
    let entries .= lsp::registration_items(params, enable);
    guard entries else { return false; }
    var entry .= rpc::first(entries);
    while entry {
        if rpc::text(rpc::field(entry, "method", 1)) == notify::DidChangeWatchedFiles {
            let key = rpc::text(rpc::field(entry, "id", 0));
            if enable { lsp::register(c.files, key, rpc::field(entry, "registerOptions", 2)); }
            else { lsp::unregister(c.files, key); }
        }
        entry .= entry.next;
    }
    true
}

// A file URI can be valid but unreadable. Acknowledge window/showDocument
// only after the editor has loaded it or handed it to the external opener.
fn document_shown(success: bool) {
    if !result.show_document { return; }
    var parsed: json::WireNode[>..] = [];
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

fn show_document(c: Connection, id: json::WireNode?, params: json::WireNode?) -> bool {
    let target = rpc::text(rpc::field(params, "uri", 0));
    if uri::scheme(target).len == 0 || contains(target, 0) { return false; }
    let external, _ = json::as_bool(rpc::field(params, "external", 1));
    if external {
        result.url.append(target);
        event::request_redraw(redraw);
    } else {
        var file: u8[>..] = [];
        if !lsp::decode_uri(target, file) { return false; }
        let selection .= rpc::field(params, "selection", 3);
        if rpc::nonnull(selection) {
            let loc = lsp::Location { target, lsp::read_range(selection) };
            open_location(location_item(c, loc), file);
        } else { visit(file); }
    }
    result.show_document = true;
    let focus, _ = json::as_bool(rpc::field(params, "takeFocus", 2));
    result.take_focus = focus;
    result.external = external;
    result.show_provider = c.client.id;
    rpc::value(result.show_id, id);
    true
}

fn language_request(c: Connection, id: json::WireNode?, method: const u8[:], params: json::WireNode?) {
    var reply: u8[>..] = [];
    var error: i64 = 0;
    var malformed = false;
    if method == req::WorkspaceConfiguration {
        malformed = !lsp::configuration_params(params);
        if !malformed { lsp::configuration(c.client, params, reply); }
    } else if method == req::WorkspaceFoldersRequest { lsp::workspace_folders(c.client, reply); }
    else if method == req::WorkDoneProgressCreate {
        malformed = !create_progress(c.client.id, params);
    } else if method == req::ShowMessageRequest {
        malformed = !lsp::message_params(params, true);
        if !malformed && show_message(c, id, params) { return; }
    } else if method == req::ApplyWorkspaceEdit {
        let edit .= json::member(params, "edit");
        if !c.client.initialized && lsp::workspace_edit(edit) {
            error = rpc::INVALID_REQUEST;
            reply.append("Server must be initialized to request workspace edits");
        } else if workspace_edit(c, edit) {
            result.workspace_provider = c.client.id;
            rpc::value(result.workspace_id, id);
            return;
        } else { malformed = true; }
    } else if method == req::RegisterCapability || method == req::UnregisterCapability {
        malformed = !register_capabilities(c, params, method == req::RegisterCapability);
    } else if method == req::ShowDocument {
        malformed = !lsp::show_document_params(params);
        if !malformed && show_document(c, id, params) { return; }
        reply.append("{\"success\":false}");
    } else if method == req::WorkspaceDiagnosticRefresh {
        // The requests leave before the answer to this one.
        if c.client.diagnostic {
            event::schedule(c.client.all_pulls, rpc::now(), 0);
            issue_pulls(c.client, c.wire, rpc::now());
        }
    } else if method == req::InlayHintRefreshRequest {
        reset_inlays(c.client.id);
    } else {
        error = rpc::METHOD_NOT_FOUND;
        format(reply, "Method not found: ", method);
    }
    if malformed {
        reply.clear();
        error = rpc::PARSE_ERROR;
        format(reply, "Malformed method call: ", method);
    }
    let _ = rpc::reply(c.wire, id, reply, error);
}

fn language_notification(c: Connection, method: const u8[:], params: json::WireNode?) {
    if method == notify::PublishDiagnostics {
        let version, valid = diagnostic_batch::version(params);
        if !valid { return; }
        let items .= json::member(params, "diagnostics");
        let prepared = work.ready && work.ticket == c.wire.decode_ticket;
        if !prepared && !diagnostic_batch::valid_items(items) { return; }
        receive_diagnostics(c, rpc::string(params, "uri"), version, "", items);
    } else if method == notify::ShowMessage && lsp::message_params(params, false) {
        let _ = show_message(c, null, params);
    } else if method == notify::Progress {
        work_done(c.client, params);
    }
}
