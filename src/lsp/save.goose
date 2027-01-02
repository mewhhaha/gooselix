// helix-term/src/commands/lsp.rs code_actions_on_save and document formatting.
// Each step yields at most one editor transaction. The caller synchronizes the
// resulting text before the next kind is requested, then writes the final text.
namespace svc;

import loader.toml_tree;
import stdx.token_list;
import lsp.language_options;

import lsp.handlers;
import lsp.requests;
import lsp_types.responses;


struct SaveAction { start: i64, end: i64, resolve: bool }
enum SaveRequest { Idle, Actions, Resolve, Formatting }
root struct SaveChain {
    taken: bool = false, active: bool = false,
    path: u8[>..] = [], index: i64 = -1,
    tab_width: i64 = 4, spaces: bool = true,
    kinds: u8[>..] = [], next_kind: i64 = 0, kind: u8[>..] = [],
    format: bool = false, deadline: i64 = 0,
    provider: i64 = 0, waiting: i64 = 0, version: i64 = 0,
    request: SaveRequest = SaveRequest.Idle,
    actions: SaveAction[>..] = [], data: u8[>..] = [],
    resolve: i64 = 0, apply: i64 = 0, checked: bool = false,
    deferred: u8[>..] = [], reply: u8[>..] = [], replied: bool = false,
    // Why the last request for code actions failed.
    failure: u8[>..] = [],
}
// Saves of several documents, or repeated ones of the same document, prepare
// side by side. The functions below work on the selected one. A later save
// waits while all of them are taken.
const SAVE_CHAINS = 4;
var first_chain = SaveChain {};
var second_chain = SaveChain {};
var third_chain = SaveChain {};
var fourth_chain = SaveChain {};
var selected_chain = 0;

fn saving() -> SaveChain& {
    if selected_chain == 0 { return first_chain; }
    if selected_chain == 1 { return second_chain; }
    if selected_chain == 2 { return third_chain; }
    return fourth_chain;
}

fn select_save(index: i64) { selected_chain = index; }

fn action_matches(kind: const u8[:], requested: const u8[:]) -> bool {
    starts_with(kind, requested) &&
        (kind.len == requested.len || kind[requested.len] == '.')
}

fn save_client() -> i64 {
    for c, i in connections {
        if c.client.id == saving().provider && c.client.initialized { return i; }
    }
    -1
}

fn save_pending() -> bool { saving().active }

fn eligible_save(index: i64, format: bool, actions: bool, kinds: u8[>..]&) -> bool {
    if index < 0 || !documents[index].servers { return false; }
    if actions && document_provider(index, lsp::Method.CodeAction) >= 0 {
        let doc = documents[index];
        var user = toml::Tree {};
        lsp::language_config(stored(doc.cwd), stored(doc.file), doc.local, user);
        configured_save_actions(user, stored(doc.language), kinds);
    }
    format && document_provider(index, lsp::Method.Formatting) >= 0
}

fn save_available(format: bool, actions: bool, file: const u8[:] = "") -> bool {
    let index = if file.len == 0 { foreground } else { document_index(file) };
    var kinds: u8[>..] = [];
    eligible_save(index, format, actions, kinds) || kinds.len > 0
}

fn clear_save_actions() {
    saving().actions.clear();
    saving().data.clear();
    saving().resolve = 0;
    saving().apply = 0;
    saving().checked = false;
}

fn abandon_request() {
    if saving().waiting > 0 {
        let index = save_client();
        if index >= 0 {
            let client = connections[index];
            let _ = rpc::cancel(client.wire, saving().waiting);
            rpc::restore_input(client.wire, saving().deferred);
        }
    }
    saving().waiting = 0;
    saving().request = SaveRequest.Idle;
    saving().deferred.clear();
    saving().reply.clear();
    saving().replied = false;
}

// A request for code actions that fails ends the save without writing. A
// failed resolution or formatter only skips its step.
fn save_failed(reason: const u8[:]) {
    let fatal = saving().request == SaveRequest.Actions;
    abandon_request();
    if !fatal { return; }
    cancel_save();
    saving().failure.append(reason);
}

fn save_failure() -> const u8[:] { saving().failure }

fn cancel_save() {
    abandon_request();
    saving().active = false;
    saving().index = -1;
    saving().path.clear();
    saving().kinds.clear();
    saving().kind.clear();
    saving().next_kind = 0;
    saving().provider = 0;
    saving().failure.clear();
    clear_save_actions();
}

fn release_save() {
    cancel_save();
    saving().taken = false;
}

fn cancel_saves(file: const u8[:] = "") {
    for i in SAVE_CHAINS {
        select_save(i);
        if saving().active && (file.len == 0 || saving().path == file) { cancel_save(); }
    }
}

// Select a chain that no save uses.
fn take_chain() -> bool {
    for i in SAVE_CHAINS {
        select_save(i);
        if !saving().taken { return true; }
    }
    false
}

// Return the chain to select before each step, or -1 if all are taken.
fn begin_save(use_lsp_format: bool, use_actions: bool, tab_width: i64, spaces: bool,
              file: const u8[:] = "") -> i64 {
    if !take_chain() { return -1; }
    saving().taken = true;
    let index = if file.len == 0 { foreground } else { document_index(file) };
    saving().format = eligible_save(index, use_lsp_format, use_actions, saving().kinds);
    if !saving().format && saving().kinds.len == 0 { return selected_chain; }
    saving().active = true;
    saving().index = index;
    saving().path.append(stored(documents[index].file));
    saving().tab_width = max(1, tab_width);
    saving().spaces = spaces;
    selected_chain
}

fn send_on_save(c: Connection, operation: SaveRequest, method: lsp::Method, params: const u8[:]) -> bool {
    // Changes to an inactive document are sent immediately by sync_hidden.
    if saving().index == foreground { send_changes(c); }
    let version = documents[saving().index].version;
    let id = rpc::request(c.wire, method, params, rpc::Request { version: version, save: true, .. });
    if id <= 0 { return false; }
    saving().request = operation;
    saving().waiting = id;
    saving().provider = c.client.id;
    saving().version = version;
    saving().deadline = rpc::now() + c.wire.timeout_ms;
    let _ = rpc::flush(c.wire);
    true
}

fn request_save_actions(c: Connection) -> bool {
    var p: u8[>..] = [];
    var starts: i64[>..] = [];
    let snapshot = document_snapshot(saving().index, c.client.encoding, starts);
    lsp::text_document(p, stored(documents[saving().index].uri));
    p.append("},\"range\":");
    lsp::write_range(p, lsp::range_to_lsp_range(snapshot, hx::range(0, snapshot.text.len)));
    p.append(",\"context\":{\"triggerKind\":1,\"only\":[");
    json::format_string(p, saving().kind);
    p.append("],\"diagnostics\":[");
    diagnostic_context(saving().path, snapshot, 0, snapshot.text.len, p);
    p.append("]}}");
    send_on_save(c, SaveRequest.Actions, lsp::Method.CodeAction, p)
}

fn prepare_save_actions(c: Connection, value: json::WireNode?) {
    if rpc::nonnull(value) && !rpc::array(value) {
        save_failed("failed to parse: invalid type, expected a sequence");
        return;
    }
    if !save_actions(value) {
        save_failed("failed to parse: data did not match any variant of untagged enum CodeActionOrCommand");
        return;
    }
    var item .= rpc::first(value);
    while item {
        let edit .= json::member(item, "edit");
        let command .= json::member(item, "command");
        let kind, named = json::as_string(json::member(item, "kind"));
        // CodeActionOrCommand deserializes a string command as a
        // standalone Command, even when it carries action-like fields.
        let _, standalone = json::as_string(command);
        if named && !standalone && !rpc::nonnull(json::member(item, "disabled")) &&
           action_matches(kind, saving().kind) {
            let resolve = c.client.resolve_action && (!rpc::nonnull(edit) || !rpc::nonnull(command));
            if resolve || rpc::object(edit) {
                let start = saving().data.len;
                if resolve { rpc::value(saving().data, item); }
                else { rpc::value(saving().data, edit); }
                saving().actions.push(SaveAction { start, saving().data.len, resolve });
            }
        }
        item .= item.next;
    }
}

fn save_actions(value: json::WireNode?) -> bool {
    var item .= rpc::first(value);
    while item {
        if !lsp::code_action(item) { return false; }
        item .= item.next;
    }
    true
}

fn save_response(c: Connection, value: json::WireNode?) {
    // Input does not wait for the answer. One for an older text is checked but not applied.
    let stale = saving().version != documents[saving().index].version;
    if saving().request == SaveRequest.Actions {
        prepare_save_actions(c, value);
        if stale { clear_save_actions(); }
    } else if stale { clear_save_actions(); }
    else if saving().request == SaveRequest.Resolve {
        let edit .= json::member(value, "edit");
        let start = saving().data.len;
        if rpc::object(edit) { rpc::value(saving().data, edit); }
        saving().actions[saving().resolve - 1] = SaveAction { start, saving().data.len, false };
    } else if saving().request == SaveRequest.Formatting && rpc::array(value) {
        let _ = document_edits(c, stored(documents[saving().index].uri), value);
    }
}

// The normal event loop owns the wire between asynchronous save steps.
// Hold a reply separately from interactive results until the save driver
// can apply it. Nested applyEdit requests still go to the normal handler.
fn select_waiting(c: Connection, id: i64) -> bool {
    for i in SAVE_CHAINS {
        select_save(i);
        if saving().active && saving().waiting == id && saving().provider == c.client.id { return true; }
    }
    false
}

fn queue_save_reply(c: Connection, id: i64, value: json::WireNode?) {
    if !select_waiting(c, id) { return; }
    saving().reply.clear();
    rpc::value(saving().reply, value);
    saving().replied = true;
    event::request_redraw(redraw);
}

fn save_error(c: Connection, id: i64, reason: const u8[:]) {
    if select_waiting(c, id) { save_failed(reason); }
}

fn take_save_reply(c: Connection) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let value, _ = json::parse(saving().reply, parsed, decoded);
    save_response(c, value);
    saving().reply.clear();
    saving().replied = false;
    saving().waiting = 0;
    saving().request = SaveRequest.Idle;
}

fn answers_at_once(name: const u8[:]) -> bool {
    let method, _ = named(lsp::METHODS, name);
    method != lsp::Method.ShowMessage && method != lsp::Method.ShowDocument
}

fn save_frame(c: Connection, bytes: const u8[:]) -> bool {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, parsed, decoded);
    if err.len > 0 { return false; }
    let kind = rpc::classify(root);
    let name = rpc::string(root, "method");
    if kind == rpc::Kind.Success || kind == rpc::Kind.Failure {
        let id = rpc::integer(root, "id", -1);
        if id == saving().waiting {
            let _ = rpc::take_request(c.wire, id);
            if kind == rpc::Kind.Failure {
                var reason: u8[>..] = [];
                protocol_error(json::member(root, "error"), reason);
                save_failed(reason);
                return true;
            }
            save_response(c, json::member(root, "result"));
            saving().waiting = 0;
            saving().request = SaveRequest.Idle;
            return true;
        }
    } else if kind == rpc::Kind.Request && answers_at_once(name) {
        // Servers can request configuration while computing the formatting
        // response. Resolve these immediately to avoid waiting on each other.
        language_request(c, json::member(root, "id"), name, json::member(root, "params"));
        return busy();
    } else if kind == rpc::Kind.Notification {
        language_notification(c, name, json::member(root, "params"));
        return false;
    }
    // Preserve unrelated interactive replies for the ordinary editor loop.
    rpc::frame(saving().deferred, bytes);
    false
}

fn await_save(c: Connection) {
    let _ = rpc::flush(c.wire);
    var bytes: u8[>..] = [];
    for _ in 16 {
        if !rpc::receive(c.wire, bytes) { break; }
        if save_frame(c, bytes) { break; }
    }
    if saving().waiting == 0 { rpc::restore_input(c.wire, saving().deferred); }
    else if c.wire.failed || c.wire.eof { save_failed(STREAM_CLOSED); }
    else if !busy() { sleep_ms(1); }
}

fn apply_save_edit(c: Connection, action: SaveAction) {
    if action.start == action.end || action.resolve { return; }
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let edit, err = json::parse(saving().data[action.start..action.end], parsed, decoded);
    if err.len == 0 { let _ = workspace_edit(c, edit); }
}

// Apply and synchronize each edit before calling again. With blocking=false,
// a true result without edits yields to the editor's normal I/O loop. A
// subsequent blocking call can finish that same chain before :quit.
fn save_step(blocking: bool = true) -> bool {
    if !save_pending() { return false; }
    let index = saving().index;
    if index < 0 || index >= documents.len ||
       !documents[index].servers || stored(documents[index].file) != saving().path {
        cancel_save();
        return false;
    }
    if busy() { return true; }
    if saving().waiting > 0 {
        let i = save_client();
        if i < 0 || !associated(documents[index], saving().provider) {
            save_failed(STREAM_CLOSED);
            return saving().active;
        }
        // Each request has the server's own timeout.
        if rpc::now() >= saving().deadline {
            var reason: u8[>..] = [];
            format(reason, "request ", saving().waiting, " timed out");
            save_failed(reason);
        } else if saving().replied {
            take_save_reply(connections[i]);
            if busy() { return true; }
        } else {
            if blocking { await_save(connections[i]); }
            return saving().active || busy();
        }
    }
    if !saving().active { return false; }
    if saving().actions.len > 0 {
        let i = save_client();
        if i < 0 || !associated(documents[index], saving().provider) ||
           (!saving().checked && saving().version != documents[index].version) { clear_save_actions(); }
        else {
            let c = connections[i];
            while saving().resolve < saving().actions.len {
                let step = saving().actions[saving().resolve];
                saving().resolve++;
                if step.resolve && send_on_save(c, SaveRequest.Resolve, lsp::Method.CodeActionResolve,
                                                saving().data[step.start..step.end]) { return true; }
            }
            saving().checked = true;
            while saving().apply < saving().actions.len {
                let edit = saving().actions[saving().apply];
                saving().apply++;
                apply_save_edit(c, edit);
                if busy() { return true; }
            }
            clear_save_actions();
        }
    }
    while saving().next_kind < saving().kinds.len {
        saving().kind.clear();
        saving().kind.append(token_list::next(saving().kinds, saving().next_kind));
        let i = document_provider(index, lsp::Method.CodeAction);
        if i >= 0 && request_save_actions(connections[i]) { return true; }
    }
    if saving().format {
        saving().format = false;
        let i = document_provider(index, lsp::Method.Formatting);
        if i >= 0 {
            let c = connections[i];
            var params: u8[>..] = [];
            lsp::text_document(params, stored(documents[index].uri));
            params.append("},\"options\":");
            lsp::formatting_options(c.client, saving().tab_width, saving().spaces, params);
            params.push('}');
            if send_on_save(c, SaveRequest.Formatting, lsp::Method.Formatting, params) { return true; }
        }
    }
    cancel_save();
    false
}
