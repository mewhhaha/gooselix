// helix-term/src/commands/lsp.rs code_actions_on_save and document formatting.
// Each step yields at most one editor transaction. The caller synchronizes the
// resulting text before the next kind is requested, then writes the final text.
namespace svc;

import lsp.requests;

namespace req = lsp_request;

struct SaveAction { start: i64, end: i64, resolve: bool }
enum SaveRequest { Idle, Actions, Resolve, Formatting }
root struct SaveChain {
    active: bool = false,
    path: u8[>..] = [],
    kinds: u8[>..] = [], next_kind: i64 = 0, kind: u8[>..] = [],
    format: bool = false, deadline: i64 = 0,
    provider: i64 = 0, waiting: i64 = 0, version: i64 = 0,
    request: SaveRequest = SaveRequest.Idle,
    actions: SaveAction[>..] = [], data: u8[>..] = [],
    resolve: i64 = 0, apply: i64 = 0, checked: bool = false,
    deferred: u8[>..] = [],
}
var saving = SaveChain {};

fn action_matches(kind: const u8[:], requested: const u8[:]) -> bool {
    requested.len > 0 && starts_with(kind, requested) &&
        (kind.len == requested.len || kind[requested.len] == '.')
}

fn configured_save_actions(user: const u8[:], language: const u8[:], out: u8[>..]&) {
    let raw = lsp::language_option(user, language, "code-actions-on-save");
    if raw.len == 0 { out.append(lsp::language(language).save_actions); }
    else { let _ = toml::array(raw, out, 0); }
}

fn save_provider(method: const u8[:]) -> i64 {
    for c, i in connections { if lsp::supports(c.client, method) { return i; } }
    -1
}

fn save_client() -> i64 {
    for c, i in connections {
        if c.client.id == saving.provider && c.client.initialized && c.client.focused { return i; }
    }
    -1
}

fn clear_save_actions() {
    saving.actions.clear();
    saving.data.clear();
    saving.resolve = 0;
    saving.apply = 0;
    saving.checked = false;
}

fn return_deferred(c: Connection) {
    if saving.deferred.len == 0 { return; }
    saving.deferred.append(c.wire.input[c.wire.consumed..]);
    c.wire.input.clear();
    c.wire.input.append(saving.deferred);
    c.wire.consumed = 0;
    saving.deferred.clear();
}

fn cancel_save() {
    if saving.waiting > 0 {
        let index = save_client();
        if index >= 0 {
            let client = connections[index];
            let _ = rpc::cancel(client.wire, saving.waiting);
            return_deferred(client);
        }
    }
    saving.active = false;
    saving.path.clear();
    saving.kinds.clear();
    saving.kind.clear();
    saving.next_kind = 0;
    saving.provider = 0;
    saving.waiting = 0;
    saving.request = SaveRequest.Idle;
    clear_save_actions();
    saving.deferred.clear();
}

fn begin_save(use_lsp_format: bool, use_actions: bool, tab_width: i64, spaces: bool) {
    cancel_save();
    if busy() || !lsp_enabled || foreground < 0 { return; }
    saving.format = use_lsp_format && save_provider(req::Formatting) >= 0;
    if use_actions && save_provider(req::CodeActionRequest) >= 0 {
        var user: u8[>..] = [];
        lsp::language_config(buffer.cwd, buffer.path, trusted, user);
        configured_save_actions(user, buffer.language, saving.kinds);
    }
    if !saving.format && saving.kinds.len == 0 { return; }
    saving.active = true;
    saving.path.append(buffer.path);
    saving.deadline = rpc::now() + 5000;
    buffer.tab_width = max(1, tab_width);
    buffer.spaces = spaces;
}

fn send_on_save(c: Connection, operation: SaveRequest, method: const u8[:], params: const u8[:]) -> bool {
    send_changes(c);
    let id = rpc::request(c.wire, method, params, rpc::Request { version: buffer.version, .. });
    if id <= 0 { return false; }
    saving.request = operation;
    saving.waiting = id;
    saving.provider = c.client.id;
    saving.version = buffer.version;
    saving.deadline = min(saving.deadline, rpc::now() + c.wire.timeout_ms);
    let _ = rpc::flush(c.wire);
    true
}

fn request_save_actions(c: Connection) -> bool {
    var p: u8[>..] = [];
    lsp::text_document(p, buffer.uri);
    p.append("},\"range\":");
    lsp::write_range(p, lsp::range_to_lsp_range(current_document(c), hx::range(0, buffer.text.len)));
    p.append(",\"context\":{\"triggerKind\":1,\"only\":[");
    json::format_string(p, saving.kind);
    p.append("],\"diagnostics\":[");
    diagnostic_context(c, 0, buffer.text.len, p);
    p.append("]}}");
    send_on_save(c, SaveRequest.Actions, req::CodeActionRequest, p)
}

fn prepare_save_actions(c: Connection, value: json::Node?) {
    var item .= rpc::first(value);
    while item {
        let edit .= json::member(item, "edit");
        let command .= json::member(item, "command");
        if !rpc::nonnull(json::member(item, "disabled")) &&
           action_matches(rpc::string(item, "kind"), saving.kind) {
            let resolve = c.client.resolve_action && (!rpc::nonnull(edit) || !rpc::nonnull(command));
            if resolve || rpc::object(edit) {
                let start = saving.data.len;
                if resolve { rpc::value(saving.data, item); }
                else { rpc::value(saving.data, edit); }
                saving.actions.push(SaveAction { start, saving.data.len, resolve });
            }
        }
        item .= item.next;
    }
}

fn save_response(c: Connection, value: json::Node?) {
    if saving.version != buffer.version { clear_save_actions(); return; }
    if saving.request == SaveRequest.Actions {
        prepare_save_actions(c, value);
    } else if saving.request == SaveRequest.Resolve {
        let edit .= json::member(value, "edit");
        let start = saving.data.len;
        if rpc::object(edit) { rpc::value(saving.data, edit); }
        saving.actions[saving.resolve - 1] = SaveAction { start, saving.data.len, false };
    } else if saving.request == SaveRequest.Formatting && rpc::array(value) {
        let _ = document_edits(c, buffer.uri, saving.version, value);
    }
}

fn save_frame(c: Connection, bytes: const u8[:]) -> bool {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, parsed, decoded);
    if err.len > 0 { return false; }
    let kind = rpc::classify(root);
    let method = rpc::string(root, "method");
    if kind == rpc::Kind.Success || kind == rpc::Kind.Failure {
        let id = rpc::integer(root, "id", -1);
        if id == saving.waiting {
            let _ = rpc::take_request(c.wire, id);
            save_response(c, json::member(root, "result"));
            saving.waiting = 0;
            saving.request = SaveRequest.Idle;
            return true;
        }
    } else if kind == rpc::Kind.Request && method != req::ShowMessageRequest && method != req::ShowDocument {
        // Servers can request configuration while computing the formatting
        // response. Resolve these immediately to avoid waiting on each other.
        language_request(c, json::member(root, "id"), method, json::member(root, "params"));
        return busy();
    } else if kind == rpc::Kind.Notification {
        language_notification(c, method, json::member(root, "params"));
        return false;
    }
    // Preserve unrelated interactive replies for the ordinary editor loop.
    rpc::frame(saving.deferred, bytes);
    false
}

fn await_save(c: Connection) {
    if saving.version != buffer.version { cancel_save(); return; }
    let _ = rpc::flush(c.wire);
    var bytes: u8[>..] = [];
    for _ in 16 {
        if !rpc::receive(c.wire, bytes) { break; }
        if save_frame(c, bytes) { break; }
    }
    if saving.waiting == 0 { return_deferred(c); }
    else if c.wire.failed || c.wire.eof { cancel_save(); }
    else if !busy() { sleep_ms(1); }
}

fn apply_save_edit(c: Connection, action: SaveAction) {
    if action.start == action.end || action.resolve { return; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let edit, err = json::parse(saving.data[action.start..action.end], parsed, decoded);
    if err.len == 0 { let _ = workspace_edit(c, edit); }
}

// The caller may interleave its own work between steps. Any edits returned
// through result must be applied and synchronized before calling again.
fn save_step() -> bool {
    if !saving.active { return false; }
    if rpc::now() >= saving.deadline || buffer.path != saving.path {
        cancel_save();
        return false;
    }
    if saving.waiting > 0 {
        let i = save_client();
        if i < 0 { cancel_save(); return false; }
        await_save(connections[i]);
        return saving.active || busy();
    }
    if saving.actions.len > 0 {
        let i = save_client();
        if i < 0 || (!saving.checked && saving.version != buffer.version) { clear_save_actions(); }
        else {
            let c = connections[i];
            while saving.resolve < saving.actions.len {
                let step = saving.actions[saving.resolve];
                saving.resolve++;
                if step.resolve && send_on_save(c, SaveRequest.Resolve, req::CodeActionResolveRequest,
                                                saving.data[step.start..step.end]) { return true; }
            }
            saving.checked = true;
            while saving.apply < saving.actions.len {
                let edit = saving.actions[saving.apply];
                saving.apply++;
                apply_save_edit(c, edit);
                if busy() { return true; }
            }
            clear_save_actions();
        }
    }
    while saving.next_kind < saving.kinds.len {
        let at = saving.next_kind;
        var end = at;
        while end < saving.kinds.len && saving.kinds[end] != 0 { end++; }
        saving.next_kind = end + 1;
        if end == at { continue; }
        saving.kind.clear();
        saving.kind.append(saving.kinds[at..end]);
        let i = save_provider(req::CodeActionRequest);
        if i >= 0 && request_save_actions(connections[i]) { return true; }
    }
    if saving.format {
        saving.format = false;
        let i = save_provider(req::Formatting);
        if i >= 0 {
            let c = connections[i];
            var params: u8[>..] = [];
            request_params(c, req::Formatting, "", 0, 0, 0, params);
            if send_on_save(c, SaveRequest.Formatting, req::Formatting, params) { return true; }
        }
    }
    cancel_save();
    false
}
