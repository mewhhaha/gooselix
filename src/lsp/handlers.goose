// helix-term/src/application/handlers/lsp.rs. Each message is parsed into
// a scratch arena. Any value held after dispatch is copied by the recipient.
namespace svc;

import lsp.annotations;
import lsp.blocking;
import lsp.save;
import lsp.action_hint;
import lsp_types.signature_help;


fn pull_diagnostics(c: Connection, r: rpc::Request, value: json::WireNode?, error: json::WireNode?) {
    let index = r.subject;
    let slot = pull_slot(index, c.client.id);
    if slot < 0 || r.id <= 0 || providers(documents[index])[slot].pull.pending != r.id { return; }
    providers(documents[index])[slot].pull.pending = 0;
    if r.version != documents[index].version { return; }
    if error {
        if rpc::boolean(json::member(error, "data"), "retriggerRequest") {
            schedule_pull(c.client, c.wire, index, 500);
        }
        return;
    }
    let kind = rpc::string(value, "kind");
    if kind != "full" && kind != "unchanged" { return; }
    let id, exists = json::as_string(json::member(value, "resultId"));
    release_bytes(providers(documents[index])[slot].pull.previous);
    providers(documents[index])[slot].pull.previous = retain_bytes(id);
    providers(documents[index])[slot].pull.has_previous = exists;
    if kind == "full" {
        receive_diagnostics(c, stored(documents[index].uri), diagnostic_batch::UNVERSIONED, svc_pool::bytes(c.client.identifier),
                            json::member(value, "items"));
    }
    var related .= rpc::first(json::member(value, "relatedDocuments"));
    while related {
        if rpc::string(related, "kind") == "full" {
            receive_diagnostics(c, related.key, diagnostic_batch::UNVERSIONED, svc_pool::bytes(c.client.identifier), json::member(related, "items"));
        }
        related .= related.next;
    }
}

// Keep the full overloaded signature list while the popup is visible.
// The renderer consumes byte coordinates in the first (unformatted) label.
root struct SignatureList {
    source: u8[>..] = [],
    version: i64 = -1,
    start: i64 = -1,
    end: i64 = -1,
    label: i64 = 0,
    selected: i64 = -1,
    suggested: i64 = -1,
    count: i64 = 0,
}
var signature_list = SignatureList {};

fn signature_parameter() -> i64, i64 { return signature_list.start, signature_list.end; }
fn signature_index() -> i64, i64 { return signature_list.selected, signature_list.count; }

fn render_signature(value: json::WireNode?, out: u8[>..]&) {
    let signatures .= json::member(value, "signatures");
    // A suggested index past the end shows the first signature, although
    // the popup still names and steps from the suggestion.
    let index = if signature_list.selected < signature_list.count { signature_list.selected } else { 0 };
    let sig .= rpc::nth(signatures, index);
    let a, b = lsp::parameter_span(value, sig);
    signature_list.start = a;
    signature_list.end = b;
    signature_list.label = rpc::string(sig, "label").len;
    lsp::signature_help(value, out, preferences.signature_docs, index);
    // A signature without any text still opens the popup.
    if out.len == 0 && signature_list.count > 0 { out.append("\n\n"); }
}

fn receive_signature(value: json::WireNode?, out: u8[>..]&, preserve: bool = false) {
    signature_list.source.clear();
    signature_list.version = buffer.version;
    signature_list.count = 0;
    var entry .= rpc::first(json::member(value, "signatures"));
    while entry { signature_list.count++; entry .= entry.next; }
    let suggested = rpc::integer(value, "activeSignature", -1);
    // Keep an overload selected with Alt-n/Alt-p when the provider keeps
    // suggesting the same index, even if the available list has shrunk.
    if preserve && signature_list.selected >= 0 && (suggested < 0 || suggested == signature_list.suggested) {
        signature_list.selected = min(signature_list.selected, signature_list.count - 1);
    } else {
        signature_list.selected = if signature_list.count == 0 { -1 } else { max(0, suggested) };
    }
    signature_list.suggested = suggested;
    if signature_list.count > 1 { rpc::value(signature_list.source, value); }
    render_signature(value, out);
}

fn move_signature(delta: i64) -> bool {
    if (signature_list.version != buffer.version && !signature.active) || signature_list.count < 2 || busy() { return false; }
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let value, err = json::parse(signature_list.source, parsed, decoded);
    if err.len > 0 { return false; }
    signature_list.selected = if delta > 0 { (signature_list.selected + 1) % signature_list.count }
                         else if signature_list.selected > 0 { signature_list.selected - 1 } else { signature_list.count - 1 };
    var content: u8[>..] = [];
    render_signature(value, content);
    if content.len == 0 { return false; }
    show(tui::PopupKind.Signature, content);
    true
}

// The answer to a command that asks every provider, when there is only one.
fn present_answer(c: Connection, r: rpc::Request, value: json::WireNode?) {
    if r.method == lsp::Method.Hover {
        begin_hover();
        if lsp::hover_result(value) { append_hover(svc_pool::bytes(c.client.name), value); }
        show_hover(0);
    } else if r.method == lsp::Method.CodeAction { action_picker(c, value); }
    else { receive_rows(c, r, value); }
}

fn language_response(c: Connection, r: rpc::Request, value: json::WireNode?) {
    if r.method == lsp::Method.DocumentDiagnostic { pull_diagnostics(c, r, value, null); return; }
    if annotation_request(r.method) {
        let malformed = if prepared_annotations(c, r) { staged_notes.batch.malformed }
                        else { !lsp::annotations_result(r.method, value) };
        if malformed {
            request_failed(c, r, if r.method == lsp::Method.InlayHint { "failed to parse: invalid inlay hints" }
                                 else { "failed to parse: invalid document highlights" });
        } else { receive_annotations(c, r, value); }
        return;
    }
    if r.id == 0 { return; }
    if r.purpose == rpc::Purpose.Hint { receive_action_hint(r, value); return; }
    if stale_request(r) { return; }
    if r.generation > 0 { collect(c, r, value); return; }
    if has_rows(c, r) { display_rows(r); return; }
    if multiple(r.method) && r.method != lsp::Method.Completion { present_answer(c, r, value); return; }
    match r.method {
        Initialize => {
            if !lsp::initialized(c.client, c.wire, value) { rpc::seal(c.wire); return; }
            open_associated(c);
            greeting.ready++;
        },
        SignatureHelp => {
            if r.purpose == rpc::Purpose.Automatic && signature.provider != c.client.id { return; }
            var text: u8[>..] = [];
            receive_signature(value, text, signature.visible);
            signature.pending = false;
            if signature.provider == c.client.id { signature.active = text.len > 0; }
            if text.len > 0 { show(tui::PopupKind.Signature, text); }
            else { result.dismiss_signature = true; event::request_redraw(redraw); }
        },
        PrepareRename => { prepared(c, r, value); },
        Rename => {
            if !rpc::nonnull(value) { return; }
            if r.target < 0 || documents[r.target].version != r.version {
                status("Rename target changed before the server responded", event::Severity.Error);
                return;
            }
            if workspace_edit(c, value) { result.renaming = true; }
            else { status("failed to parse: invalid workspace edit", event::Severity.Error); }
        },
        Formatting => { formatted(c, r, value); },
        RangeFormatting => { formatted(c, r, value); },
        Completion => {
            if r.purpose == rpc::Purpose.Refill { replace_incomplete(c.client.id, r.cursor, value); }
            else { complete(value, r.cursor, r.purpose == rpc::Purpose.Automatic, c.client.id); }
        },
        ResolveCompletionItem => { resolved_preview(c, r, value); },
        CodeActionResolve => { perform_action(c, value); },
        DocumentLinkResolve => { resolved_link(r, rpc::string(value, "target")); },
        _ => {},
    }
}

fn formatted(c: Connection, r: rpc::Request, value: json::WireNode?) {
    let uri = if r.target < 0 { buffer.uri[..] } else { stored(documents[r.target].uri) };
    if rpc::nonnull(value) { let _ = document_edits(c, uri, value); }
}

// helix-lsp/src/jsonrpc.rs::ErrorCode and lib.rs::Error.
let STREAM_CLOSED = "server closed the stream";

fn protocol_error(error: json::WireNode?, out: u8[>..]&) {
    let code = rpc::integer(error, "code");
    out.append("protocol error: ");
    match code {
        rpc::PARSE_ERROR => { out.append("ParseError"); },
        rpc::INVALID_REQUEST => { out.append("InvalidRequest"); },
        rpc::METHOD_NOT_FOUND => { out.append("MethodNotFound"); },
        rpc::INVALID_PARAMS => { out.append("InvalidParams"); },
        rpc::INTERNAL_ERROR => { out.append("InternalError"); },
        _ => { format(out, "ServerError(", code, ")"); },
    }
    format(out, ": ", rpc::string(error, "message"));
}

fn language_error(c: Connection, r: rpc::Request, error: json::WireNode?) {
    if r.method == lsp::Method.DocumentDiagnostic { pull_diagnostics(c, r, null, error); return; }
    var reason: u8[>..] = [];
    protocol_error(error, reason);
    request_failed(c, r, reason);
}

// The commands in helix-term/src/commands/lsp.rs treat an error, a malformed
// result and a timeout alike. Those that merge the answers of several servers
// log the failure and continue without it. The others report the reason.
fn request_failed(c: Connection, r: rpc::Request, reason: const u8[:]) {
    let explicit = r.method == lsp::Method.DocumentHighlight && r.purpose == rpc::Purpose.Command;
    if annotation_request(r.method) && !explicit {
        // The other annotation requests only log a failure.
        if r.method == lsp::Method.InlayHint && annotation_target(c.client, r, false).index >= 0 {
            status(reason, event::Severity.Error);
        }
        receive_annotations(c, r, null, true);
        return;
    }
    if r.id == 0 || stale_request(r) || r.purpose == rpc::Purpose.Hint { return; }
    if r.generation > 0 { collect(c, r, null); return; }
    if multiple(r.method) && r.method != lsp::Method.Completion { present_answer(c, r, null); return; }
    match r.method {
        // As in Helix, the server finds its input closed and is expected to exit.
        Initialize => { rpc::seal(c.wire); },
        SignatureHelp => {
            if r.purpose == rpc::Purpose.Automatic && signature.provider == c.client.id { signature.pending = false; }
        },
        DocumentLinkResolve => { resolved_link(r, ""); },
        ResolveCompletionItem => { resolved_preview(c, r, null); },
        Completion => {
            if r.purpose != rpc::Purpose.Refill { complete(null, r.cursor, r.purpose == rpc::Purpose.Automatic); }
        },
        PrepareRename => { if preparing_rename(c, r) { status(reason, event::Severity.Error); } },
        Rename => { status(reason, event::Severity.Error); },
        DocumentHighlight => { status(reason, event::Severity.Error); },
        _ => {},
    }
}

fn dispatch(c: Connection, bytes: const u8[:]) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(bytes, parsed, decoded);
    dispatch_parsed(c, root);
}

fn dispatch_parsed(c: Connection, root: json::WireNode?) {
    guard root else {
        let _ = rpc::reply(c.wire, null, "Parse error", rpc::PARSE_ERROR);
        return;
    }
    let kind = rpc::classify(root);
    let id .= json::member(root, "id");
    if kind == rpc::Kind.Success || kind == rpc::Kind.Failure {
        let r = rpc::take_request(c.wire, rpc::number(id));
        if r.save && kind == rpc::Kind.Success { queue_save_reply(c, r.id, json::member(root, "result")); }
        else if r.save {
            var reason: u8[>..] = [];
            protocol_error(json::member(root, "error"), reason);
            save_error(c, r.id, reason);
        }
        else if kind == rpc::Kind.Success { language_response(c, r, json::member(root, "result")); }
        else { language_error(c, r, json::member(root, "error")); }
    } else {
        let method = rpc::string(root, "method");
        let params .= json::member(root, "params");
        if kind == rpc::Kind.Notification { language_notification(c, method, params); }
        else if kind == rpc::Kind.Request { language_request(c, id, method, params); }
        else { let _ = rpc::reply(c.wire, id, "Invalid request", rpc::INVALID_REQUEST); }
    }
}

// Yield to the terminal frequently without sleeping between CPU slices or
// short writes. A peer stalled partway through a frame falls back to the
// normal wait once the initial burst has passed.
fn transport_timeout(timeout: i64) -> i64 {
    if timeout <= 0 { return timeout; }
    let available = !busy();
    if available && incoming::packet.state.ticket != 0 { return 0; }
    let now = rpc::now();
    var next = if available { completion_timeout(timeout, now) } else { timeout };
    if available && menu.resolve_due.deadline >= 0 {
        next = min(next, max(0, menu.resolve_due.deadline - now));
    }
    for c in connections {
        if c.wire.gone && c.wire.pending.len > 0 { return 0; }
        if rpc::queued(c.wire) {
            if c.wire.more_output { return 0; }
            if c.wire.last_write >= 0 && now - c.wire.last_write < 80 { next = min(next, 1); }
        }
        if available && c.wire.input.len > c.wire.consumed && c.wire.last_read >= 0 &&
           now - c.wire.last_read < 80 { next = min(next, 1); }
    }
    next
}

// A tiny update can still replace a large previous report. Route only
// diagnostic publications through the resumable comparison path in that
// case, so unrelated short messages continue to dispatch immediately.
fn large_predecessor(c: Connection, root: json::WireNode?) -> bool {
    if report_counts.large == 0 && diagnostic_records().entries.len < 4096 { return false; }
    let kind = rpc::classify(root);
    if kind == rpc::Kind.Notification {
        if rpc::string(root, "method") != lsp::wire_name(lsp::Notification.PublishDiagnostics) { return false; }
    } else if kind == rpc::Kind.Success {
        let id = rpc::integer(root, "id");
        var pull = false;
        for r in rpc::pending(c.wire) {
            if r.id == id { pull = r.method == lsp::Method.DocumentDiagnostic; break; }
        }
        if !pull { return false; }
    } else { return false; }
    true
}

fn prepare_rows(c: Connection, payload: const u8[:], deadline_ns: i64) -> bool {
    let list = incoming::packet.state.report;
    if list < 0 { return true; }
    let root .= incoming::node(0);
    if rpc::classify(root) != rpc::Kind.Success { return true; }
    let result_index = incoming::member(0, "result");
    if result_index != list && incoming::member(result_index, "items") != list { return true; }
    let id = rpc::integer(root, "id");
    for r in rpc::pending(c.wire) {
        if r.id != id || r.save { continue; }
        if result_index == list && annotation_request(r.method) {
            return prepare_annotations(c, r, list, payload, deadline_ns);
        }
        if stale_request(r) { continue; }
        if r.method == lsp::Method.Completion { return prepare_options(c, list, payload, r.cursor, deadline_ns); }
        if result_index == list { return project_rows(c, r, list, deadline_ns); }
        break;
    }
    true
}

fn consume_frame(c: Connection, past: i64) {
    c.wire.consumed = past;
    diagnostic_batch::consumed(c.wire.reports);
}

fn next_frame(c: Connection, deadline_ns: i64) -> bool {
    let at, len = rpc::frame_range(c.wire);
    if at < 0 { return false; }
    if diagnostic_batch::discarded(c.wire.reports) {
        consume_frame(c, at + len);
        return true;
    }
    let payload = rpc::input(c.wire)[at..at + len];
    let tail = rpc::input(c.wire)[at + len..];
    if len < incoming::THRESHOLD && c.wire.decode_ticket == 0 {
        if !rpc::fits_nodes(payload, unix::document_limit() / 64) { c.wire.failed = true; return false; }
        var body: u8[>..] = [];
        body.append(payload);
        var parsed: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, _ = json::parse(body, parsed, decoded);
        diagnostic_batch::coalesce(c.wire.reports, root, tail);
        if diagnostic_batch::discarded(c.wire.reports) {
            consume_frame(c, at + len);
            return true;
        }
        if !large_predecessor(c, root) {
            consume_frame(c, at + len);
            dispatch_parsed(c, root);
            return true;
        }
    }
    if c.wire.decode_ticket == 0 {
        c.wire.decode_ticket = incoming::claim(len);
        if c.wire.decode_ticket == 0 { return false; }
        for r in rpc::pending(c.wire) {
            if !r.save && r.method == lsp::Method.Completion { incoming::expect_completion(r.id); }
        }
    }
    let state = incoming::step(payload, deadline_ns);
    if state == incoming::Result.Pending { return false; }
    if state == incoming::Result.Ready {
        diagnostic_batch::coalesce(c.wire.reports, incoming::node(0), tail);
        if diagnostic_batch::discarded(c.wire.reports) {
            consume_frame(c, at + len);
            rpc::rewind_decode(c.wire);
            return false;
        }
        if !prepare_diagnostics(c, payload, deadline_ns) || !prepare_rows(c, payload, deadline_ns) {
            return false;
        }
    }
    consume_frame(c, at + len);
    if state == incoming::Result.Ready { dispatch_parsed(c, incoming::node(0)); }
    else if state == incoming::Result.Overflow { c.wire.failed = true; }
    else { let _ = rpc::reply(c.wire, null, "Parse error", rpc::PARSE_ERROR); }
    rpc::rewind_decode(c.wire);
    // A second large packet from this peer should not starve another
    // connection already waiting to claim the scratch arena.
    false
}

fn abandon_reply(c: Connection, r: rpc::Request, reason: const u8[:]) {
    if r.save { save_error(c, r.id, reason); }
    else if r.method == lsp::Method.DocumentDiagnostic { pull_diagnostics(c, r, null, null); }
    else { request_failed(c, r, reason); }
}

// Every request ends when its server goes away, also through :lsp-stop.
fn abandon_replies(c: Connection) {
    while c.wire.pending.len > 0 {
        let r = rpc::take_request(c.wire, rpc::pending(c.wire)[0].id);
        abandon_reply(c, r, STREAM_CLOSED);
    }
}

fn poll_lost(c: Connection) {
    event::dismiss(c.client.changed);
    event::dismiss(c.client.next_pull);
    event::dismiss(c.client.next_details);
    event::dismiss(c.client.all_pulls);
    abandon_replies(c);
}

fn poll_connection(c: Connection) {
    if c.wire.gone { poll_lost(c); return; }
    if c.wire.handle <= 0 { return; }
    let now = rpc::now();
    if event::due(c.client.changed, now) { send_changes(c); }
    issue_pulls(c.client, c.wire, now);
    issue_details(c.client, c.wire, now);
    let expired = if c.wire.decode_ticket == 0 { rpc::expire(c.wire, now, true) } else { rpc::Request {} };
    if expired.id > 0 {
        var reason: u8[>..] = [];
        format(reason, "request ", expired.id, " timed out");
        abandon_reply(c, expired, reason);
    }
    let deadline_ns = clock_ns() + 2500000;
    let _ = rpc::flush(c.wire, deadline_ns);
    for _ in 32 {
        if busy() || !next_frame(c, deadline_ns) || clock_ns() >= deadline_ns { break; }
    }
    if c.wire.failed || (c.wire.eof && c.wire.consumed == c.wire.input.len) {
        var message: u8[>..] = [];
        format(message, "Language server exited: ", svc_pool::bytes(c.client.name));
        // What the lost requests have to say comes first.
        abandon_replies(c);
        status(message);
        clear_action_hints(c.client.id);
        remove_reports(c.client.id);
        lose_connection(c);
    } else if rpc::queued(c.wire) && clock_ns() < deadline_ns { let _ = rpc::flush(c.wire, deadline_ns); }
}

fn language_item(item: Item, bytes: const u8[:], budget: hx::EditBudget) -> bool {
    if item.kind == ItemKind.Jump || item.kind == ItemKind.Symbol { open_location(item, bytes); return true; }
    if item.kind == ItemKind.Completion && item.row != 0 { local_completion(item, bytes, budget); return true; }
    if item.kind != ItemKind.Completion && item.kind != ItemKind.CodeAction && item.kind != ItemKind.Execute {
        return false;
    }
    for c in connections {
        if c.client.id != item.provider || !c.client.initialized { continue; }
        if item.kind == ItemKind.Execute { execute(c, bytes, null); return true; }
        var parsed: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let value, _ = json::parse(bytes, parsed, decoded);
        guard value else { return true; }
        let meta = rpc::Request { cursor: item.index, version: buffer.version, .. };
        if item.kind == ItemKind.Completion {
            if c.client.resolve_completion && !item.resolved && !resolved_contents(value) {
                // Like the Rust UI, finish the acceptance before processing
                // the next keystroke. A slow or failed resolution falls
                // back to the original item and never drops the insertion.
                let id = if item.pending > 0 { item.pending }
                         else { rpc::request(c.wire, lsp::Method.ResolveCompletionItem, bytes, meta) };
                var answer: u8[>..] = [];
                if wait_response(c, id, rpc::now() + c.wire.timeout_ms, answer) {
                    var nodes: json::WireNode[>..] = [];
                    var strings: u8[>..] = [];
                    let resolved, err = json::parse(answer, nodes, strings);
                    if err.len == 0 && rpc::string(resolved, "label").len > 0 {
                        buffer.encoding = c.client.encoding;
                        apply_completion(resolved, item.index, c.client.id, budget);
                        return true;
                    }
                }
            }
            buffer.encoding = c.client.encoding;
            apply_completion(value, item.index, c.client.id, budget);
        } else {
            // A plain Command is complete. A CodeAction can be resolved
            // when either edit or command was omitted, even without data.
            let command .= json::member(value, "command");
            let _, plain = json::as_string(command);
            if !plain && c.client.resolve_action &&
               (!rpc::nonnull(json::member(value, "edit")) || !rpc::nonnull(command)) {
                let seq = rpc::request(c.wire, lsp::Method.CodeActionResolve, bytes, meta);
                var answer: u8[>..] = [];
                if wait_response(c, seq, rpc::now() + c.wire.timeout_ms, answer) {
                    var nodes: json::WireNode[>..] = [];
                    var strings: u8[>..] = [];
                    let resolved, err = json::parse(answer, nodes, strings);
                    if err.len == 0 && rpc::object(resolved) {
                        perform_action(c, resolved);
                        return true;
                    }
                }
            }
            perform_action(c, value);
        }
        return true;
    }
    status("Language server is no longer available");
    true
}
