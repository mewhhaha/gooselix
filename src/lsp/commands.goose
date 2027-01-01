// helix-term/src/commands/lsp.rs and the LSP commands in commands/typed.rs.
namespace svc;

import lsp.groups;
import lsp.links;
import core.textobject;
import core.command_line;
import stdx.token_list;

namespace req = lsp_request;

root struct Deferred {
    name: u8[>..] = [], arg: u8[>..] = [],
    cursor: i64 = 0, start: i64 = 0, end: i64 = 0, version: i64 = -1,
}

var deferred = Deferred {};

// helix-term/src/handlers/completion.rs. A request outlives the key that
// issued it. A mode switch or motion cancels the request even if it ends
// at the same cursor and the language server ignores cancellation.
struct CompletionTrigger {
    version: i64 = -1, view: i64 = -1, cursor: i64 = -1, trigger: i64 = -1,
}
var completion_request = CompletionTrigger {};

root struct CompletionEdit {
    ranges: hx::Range[>..] = [], primary: i64 = 0, cursor: i64 = 0,
}
var completion_edit = CompletionEdit {};

fn cancel_completion() {
    cancel_resolution();
    cancel_local_completion();
    if completion_request.version < 0 { return; }
    completion_request = CompletionTrigger {};
    completion_edit.ranges.clear();
    clear_positions();
    if deferred.name == "completion" || deferred.name == "auto_completion" { deferred.version = -1; }
    discard_group(req::Completion);
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            if r.method == req::Completion || (r.method == req::ResolveCompletionItem && r.context > 0) {
                let _ = rpc::cancel(c.wire, r.id);
            } else { i++; }
        }
    }
}

fn initial_request(r: rpc::Request) -> bool {
    r.method == req::Completion && r.context != 2
}

fn awaiting_completion() -> bool {
    if completion_request.version != buffer.version { return false; }
    for c in connections {
        for r in rpc::pending(c.wire) { if initial_request(r) { return true; } }
    }
    false
}

// Each provider may use a different LSP character encoding.
fn hold_positions() -> bool {
    if pending_positions.len > 0 { return true; }
    for c in connections {
        for r in rpc::pending(c.wire) {
            if !initial_request(r) { continue; }
            var queue = CompletionQueue { provider: c.client.id, encoding: c.client.encoding, .. };
            if !cursor_shifts(queue, r.cursor, true) { clear_positions(); return false; }
            pending_positions.push(queue);
            break;
        }
    }
    true
}

// Preserve the positions the server saw when Insert text changes while
// a response is pending. Deleting the trigger itself cancels the request.
fn stage_completion(cursor: i64, ranges: const hx::Range[:], primary: i64, view: i64) {
    if !awaiting_completion() && !path_work::active() { return; }
    if cursor < completion_request.trigger || view != completion_request.view ||
       ranges.len != buffer.ranges.len || primary != buffer.primary {
        cancel_completion();
        return;
    }
    if !hold_positions() { cancel_completion(); return; }
    completion_edit.ranges.clear();
    completion_edit.ranges.append(ranges);
    completion_edit.primary = primary;
    completion_edit.cursor = cursor;
}

// Run after the service snapshot changes, before stale requests are
// discarded. Recheck every cursor line. A query already answered by one
// provider still has to wait for the other providers in the same group.
fn continue_completion() {
    let cursor = completion_edit.cursor;
    selections(completion_edit.ranges, completion_edit.primary, false, 1);
    completion_edit.ranges.clear();
    for &queue in pending_positions {
        if queue.shifts.len > 0 && !cursor_shifts(queue, cursor, false) { cancel_completion(); return; }
    }
    for &answer in answers {
        if !initial_request(answer.meta) { continue; }
        if answer.queue.shifts.len > 0 && !cursor_shifts(answer.queue, cursor, false) {
            cancel_completion();
            return;
        }
        answer.meta.version = buffer.version;
        answer.meta.cursor = cursor;
    }
    for c in connections {
        for &r in rpc::pending(c.wire) {
            if !initial_request(r) { continue; }
            r.version = buffer.version;
            r.cursor = cursor;
        }
    }
    completion_request.version = buffer.version;
    completion_request.cursor = cursor;
    if completion_window.meta.generation > 0 {
        completion_window.meta.version = buffer.version;
        completion_window.meta.cursor = cursor;
    }
}

fn completion_context(enabled: bool) {
    if completion_request.version >= 0 && (!enabled || completion_request.version != buffer.version ||
       completion_request.view != focus_view || completion_request.cursor != focus_cursor) {
        cancel_completion();
    }
}


// helix-term/src/handlers/signature_help.rs. Entering insert mode or
// typing a trigger starts a 120ms debounce. Ordinary edits and movements
// retrigger only while an earlier request is pending or open.
struct Signature {
    version: i64 = -1, cursor: i64 = -1, provider: i64 = 0, active: bool = false,
    pending: bool = false, visible: bool = false, timer: event::Debounce = event::Debounce {},
}
var signature = Signature {};
var signature_docs = true;

fn signature_trigger(c: Connection, cursor: i64) -> const u8[:] {
    for ch in split(svc_pool::bytes(c.client.signature_triggers), '\x00') {
        if ch.len > 0 && ends_with(snapshot_text()[..cursor], ch) { return ch; }
    }
    ""
}

fn cancel_signature() {
    if signature.provider == 0 { return; }
    for c in connections {
        if c.client.id != signature.provider { continue; }
        for r in rpc::pending(c.wire) {
            if r.method == req::SignatureHelpRequest && r.context == 1 {
                let _ = rpc::cancel(c.wire, r.id);
                break;
            }
        }
    }
    if signature.active { result.dismiss_signature = true; event::request_redraw(redraw); }
    signature = Signature {};
}

fn signature_context(cursor: i64, enabled: bool, show_docs: bool = true, visible: bool = false) {
    signature_docs = show_docs;
    if !enabled || cursor < 0 || cursor > buffer.length { cancel_signature(); return; }
    for c in connections {
        if !lsp::supports(c.client, req::SignatureHelpRequest) { continue; }
        let now = rpc::now();
        if signature.provider != c.client.id {
            cancel_signature();
            signature.provider = c.client.id;
            event::schedule(signature.timer, now, 120);
        }
        // Ctrl-c closes the popup without ending the active request session.
        // A later edit can reopen it, without restoring a hidden overload.
        signature.visible = visible;
        if signature.version != buffer.version || signature.cursor != cursor {
            if signature.active || signature.pending ||
               (signature.version != buffer.version && signature_trigger(c, cursor).len > 0) {
                event::schedule(signature.timer, now, 120);
            }
            signature.version = buffer.version;
            signature.cursor = cursor;
        }
        if event::due(signature.timer, now) {
            signature.pending = send_request(c, req::SignatureHelpRequest, "", cursor, cursor, cursor, true);
        }
        return;
    }
    cancel_signature();
}

fn retrigger_signature() {
    if !signature.active && !signature.pending { return; }
    signature.visible = false;
    event::schedule(signature.timer, rpc::now(), 120);
}

// A movement sets the selection, even if the cursor cannot move.
fn refresh_signature() {
    if signature.active || signature.pending { event::schedule(signature.timer, rpc::now(), 120); }
}

fn trigger_character(c: Connection, cursor: i64) -> const u8[:] {
    for ch in split(svc_pool::bytes(c.client.triggers), '\x00') {
        if ch.len > 0 && ends_with(snapshot_text()[..cursor], ch) { return ch; }
    }
    ""
}

// A character before the cursor that asks for completions by itself.
fn completion_character(cursor: i64) -> bool {
    if cursor <= 0 || cursor > buffer.length { return false; }
    for c in connections {
        if !c.client.focused || !c.client.initialized || !lsp::has_feature(c.client, "completion") { continue; }
        if trigger_character(c, cursor).len > 0 { return true; }
    }
    snapshot_text()[cursor - 1] == '/' && paths_enabled()
}

fn method_for(name: const u8[:]) -> const u8[:] {
    if name == "goto_definition" { return req::GotoDefinition; }
    if name == "goto_declaration" { return req::GotoDeclaration; }
    if name == "goto_type_definition" { return req::GotoTypeDefinition; }
    if name == "goto_implementation" { return req::GotoImplementation; }
    if name == "goto_reference" { return req::References; }
    if name == "select_references_to_symbol_under_cursor" { return req::DocumentHighlightRequest; }
    if name == "hover" { return req::HoverRequest; }
    if name == "signature_help" { return req::SignatureHelpRequest; }
    if name == "completion" || name == "auto_completion" { return req::Completion; }
    if name == "symbol_picker" || name == "lsp_or_syntax_symbol_picker" { return req::DocumentSymbolRequest; }
    if name == "workspace_symbol_picker" || name == "lsp_or_syntax_workspace_symbol_picker" {
        return req::WorkspaceSymbolRequest;
    }
    if name == "code_action" { return req::CodeActionRequest; }
    if name == "rename_symbol" { return req::Rename; }
    if name == "prepare_rename" { return req::PrepareRenameRequest; }
    if name == "format_selections" { return req::RangeFormatting; }
    if name == "format" || name == "fmt" { return req::Formatting; }
    if name == "lsp-workspace-command" { return req::ExecuteCommand; }
    ""
}

fn request_params(c: Connection, method: const u8[:], arg: const u8[:],
                  cursor: i64, start: i64, end: i64, p: u8[>..]&, auto: bool = false, incomplete: bool = false) {
    if method == req::WorkspaceSymbolRequest {
        p.append("{\"query\":");
        json::format_string(p, arg);
        p.push('}');
        return;
    }
    let doc = current_document(c);
    lsp::text_document(p, buffer.uri);
    p.push('}');
    if method == req::RangeFormatting || method == req::CodeActionRequest || method == req::InlayHintRequest {
        p.append(",\"range\":");
        lsp::write_range(p, lsp::range_to_lsp_range(doc, hx::range(start, end)));
    }
    if method == req::Formatting || method == req::RangeFormatting {
        p.append(",\"options\":");
        lsp::formatting_options(c.client, buffer.tab_width, buffer.spaces, p);
    } else if method == req::CodeActionRequest {
        format(p, ",\"context\":{\"triggerKind\":", if auto { 2 } else { 1 }, ",\"diagnostics\":[");
        diagnostic_context(c, start, end, p);
        p.append("]}");
    } else if method != req::DocumentSymbolRequest && method != req::InlayHintRequest &&
              method != req::DocumentColor && method != req::DocumentLinkRequest {
        p.append(",\"position\":");
        lsp::write_position(p, lsp::pos_to_lsp_pos(doc, cursor));
        if method == req::References {
            p.append(",\"context\":{\"includeDeclaration\":");
            json::format_bool(p, include_declarations);
            p.push('}');
        }
        if method == req::Completion {
            let trigger = trigger_character(c, cursor);
            if incomplete { p.append(",\"context\":{\"triggerKind\":3}"); }
            else if auto && trigger.len > 0 {
                p.append(",\"context\":{\"triggerKind\":2,\"triggerCharacter\":");
                json::format_string(p, trigger);
                p.push('}');
            } else { p.append(",\"context\":{\"triggerKind\":1}"); }
        }
        if method == req::Rename {
            p.append(",\"newName\":");
            json::format_string(p, arg);
        }
    }
    p.push('}');
}

fn send_request(c: Connection, method: const u8[:], arg: const u8[:],
                cursor: i64, start: i64, end: i64, auto: bool = false, group: i64 = 0, incomplete: bool = false) -> bool {
    var params: u8[>..] = [];
    if method == req::DocumentHighlightRequest && !auto { focus(cursor, start, end, focus_view); }
    if method == req::DocumentSymbolRequest { outlined.clear(); outlined.append(buffer.uri); }
    request_params(c, method, arg, cursor, start, end, params, auto, incomplete);
    send_changes(c);
    let formatting = method == req::Formatting || method == req::RangeFormatting;
    let target = if formatting || method == req::Rename { foreground } else { -1 };
    // Each fresh interactive request supersedes a pending one of the same kind.
    var i = 0;
    while i < c.wire.pending.len {
        let r = rpc::pending(c.wire)[i];
        if r.save || r.target != target { i++; continue; }
        if r.method == method && auto && r.context == 0 { return false; }
        if r.method == method { let _ = rpc::cancel(c.wire, r.id); }
        else { i++; }
    }
    let context = if method == req::WorkspaceSymbolRequest && menu.dynamic_symbols { symbol_generation }
                  else if incomplete { 2 } else if auto { 1 } else { 0 };
    let meta = rpc::Request { version: buffer.version, cursor: cursor, context: context, generation: group, target: target, .. };
    return rpc::request(c.wire, method, params, meta) > 0;
}

// Called after editing an unselected completion's filter. Complete lists
// remain local. Only servers returning isIncomplete receive a new request,
// and none does if the edit left the filter alone.
fn refilter_completion(cursor: i64, waiting: bool = false) -> bool {
    var before: u8[>..] = [];
    before.append(filter_text);
    if !change_filter(cursor,waiting) { return false; }
    if !awaiting_completion() { completion_request = CompletionTrigger { buffer.version, focus_view, cursor, cursor }; }
    let fresh = hx::fragment(snapshot_text(), completion::word_edit(snapshot_text(), cursor));
    render_completions(cursor, fresh.len > filter_text.len);
    if menu_count() == 0 && !awaiting_local_completion() { return false; }
    if fresh == before { return true; }
    for queue in completion_queues {
        if !queue.incomplete { continue; }
        let provider = queue.provider;
        for c in connections {
            if c.client.id == provider && lsp::supports(c.client, req::Completion) {
                let _ = send_request(c, req::Completion, "", cursor, cursor, cursor, true, 0, true);
            }
        }
    }
    true
}

// A paste or a deletion ahead of the cursor leaves an open menu as it is.
// Its rows now replace the pasted text as well, just like text typed since
// the response.
fn hold_completion(cursor: i64) -> bool {
    if !filter_active() || cursor <= 0 || cursor > snapshot_text().len || !advance_shifts(cursor) { return false; }
    filter_text.clear();
    filter_text.append(hx::fragment(snapshot_text(), completion::word_edit(snapshot_text(), cursor)));
    for &item in menu.items {
        if item.end == filter_cursor { item.end = cursor; }
        item.index = cursor;
    }
    filter_cursor = cursor;
    filter_version = buffer.version;
    menu.version = buffer.version;
    true
}

fn workspace_query(pattern: const u8[:], paste: bool = false) {
    if !menu.dynamic_symbols || menu.version != buffer.version || pattern == symbol_query { return; }
    symbol_generation++;
    symbol_query.clear();
    symbol_query.append(pattern);
    cancel_symbol_query();
    event::schedule(symbol_due, rpc::now(), if paste { 0 } else if menu.syntax_search { 275 } else { 100 });
}

fn cancel_symbol_query() {
    if scan.running { cancel_tag_query(); }
    event::dismiss(symbol_due);
    if !symbol_pending { return; }
    symbol_pending = false;
    discard_group(req::WorkspaceSymbolRequest);
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            if r.method == req::WorkspaceSymbolRequest && r.context > 0 { let _ = rpc::cancel(c.wire, r.id); }
            else { i++; }
        }
    }
}

fn suspend_tags() {
    let restart = scan.running;
    stop_tags();
    reap_tags(true);
    if restart { event::schedule(symbol_due, rpc::now(), 0); }
}

fn poll_symbols() {
    if retiring_scans.len > 0 { reap_tags(false); }
    let current = current_symbols(symbol_generation);
    if (!current || !menu.syntax_search) && (scan.workspace.len > 0 || tag_channel.pid > 0) { stop_tags(); }
    if !current { cancel_symbol_query(); return; }
    if busy() { return; }
    if menu.syntax_search {
        if event::due(symbol_due, rpc::now()) { start_tags(symbol_query); }
        if scan.running { advance_tags(); }
        return;
    }
    if !event::due(symbol_due, rpc::now()) { return; }
    var providers: Connection[>..] = [];
    for c in connections {
        if lsp::supports(c.client, req::WorkspaceSymbolRequest) { providers.push(c); }
    }
    var group = 0;
    if providers.len > 1 { group = next_group; next_group++; }
    symbol_pending = true;
    var query: u8[>..] = [];
    query.append(symbol_query);
    var sent = 0;
    for c in providers {
        if send_request(c, req::WorkspaceSymbolRequest, query, 0, 0, 0, false, group) { sent++; }
    }
    if sent == 0 {
        begin_symbols(true, true);
        finish_symbols();
    }
}

fn rename_prompt(text: const u8[:]) {
    result.prompt_kind.append("rename_symbol");
    result.prompt.append(text);
    event::request_redraw(redraw);
}

fn rename_word() -> const u8[:] {
    let target = rename_target;
    if hx::next_char(snapshot_text(), target.start) < target.end { return snapshot_text()[target.start..target.end]; }
    let range = hx::textobject_word(snapshot_text(), hx::point(target.cursor), false, false);
    return hx::fragment(snapshot_text(), range);
}

fn prepare_rename(cursor: i64, start: i64, end: i64) -> bool {
    rename_target = RenameTarget {};
    var fallback = -1;
    for c, i in connections {
        if !lsp::supports(c.client, req::Rename) { continue; }
        if fallback < 0 { fallback = i; }
        if c.client.prepare_rename { fallback = i; break; }
    }
    if fallback < 0 { return false; }
    let c = connections[fallback];
    rename_target = RenameTarget { c.client.id, buffer.version, cursor, start, end, c.client.prepare_rename };
    if c.client.prepare_rename {
        if !send_request(c, req::PrepareRenameRequest, "", cursor, start, end) {
            rename_target = RenameTarget {};
            status("Language server unavailable", event::Severity.Error);
        }
    } else { rename_prompt(rename_word()); }
    true
}

// At most one outstanding preparation can open a prompt.
fn preparing_rename(c: Connection) -> bool {
    if !rename_target.pending || rename_target.provider != c.client.id ||
       rename_target.version != buffer.version { return false; }
    rename_target.pending = false;
    true
}

fn prepared(c: Connection, value: json::WireNode?) {
    if !preparing_rename(c) { return; }
    if !rpc::nonnull(value) {
        status("lsp did not respond to prepare rename request", event::Severity.Error);
        return;
    }
    let bare = lsp::range_value(value);
    if !bare {
        let placeholder, ok = json::as_string(json::member(value, "placeholder"));
        let _, fallback = json::as_bool(json::member(value, "defaultBehavior"));
        if ok && lsp::range_field(value, "range") { rename_prompt(placeholder); }
        else if fallback { rename_prompt(rename_word()); }
        else {
            status("failed to parse: data did not match any variant of untagged enum PrepareRenameResponse",
                   event::Severity.Error);
        }
        return;
    }
    let range = lsp::lsp_range_to_range(current_document(c), lsp::read_range(value));
    if range.anchor < 0 || range.head < 0 {
        status("lsp sent invalid selection range for rename", event::Severity.Error);
        return;
    }
    rename_prompt(hx::fragment(snapshot_text(), range));
}

fn submit_rename(arg: const u8[:], cursor: i64, start: i64, end: i64) {
    let target = rename_target;
    let valid = focused(cursor, start, end);
    rename_target = RenameTarget {};
    if !valid { status("Rename target changed", event::Severity.Error); return; }
    for c in connections {
        if c.client.id != target.provider || !lsp::supports(c.client, req::Rename) { continue; }
        if send_request(c, req::Rename, arg, cursor, start, end) { return; }
    }
    status("Rename language server is no longer available", event::Severity.Error);
}

fn execute(c: Connection, command: const u8[:], args: json::WireNode?) {
    if command.len == 0 { return; }
    var raw: u8[>..] = [];
    if rpc::array(args) { rpc::value(raw,args); }
    execute_payload(c,command,raw);
}

fn execute_payload(c: Connection, command: const u8[:], args: const u8[:]) {
    var p: u8[>..] = [];
    p.append("{\"command\":");
    json::format_string(p, command);
    p.append(",\"arguments\":");
    p.append(if args.len > 0 { args } else { "[]" });
    p.push('}');
    if !lsp::capability(c.client, "executeCommandProvider") {
        status("Language server does not support executing commands", event::Severity.Error);
        return;
    }
    if has_workspace_edits() {
        result.command_provider = c.client.id;
        result.after_command.append(p);
        return;
    }
    send_changes(c);
    let _ = rpc::request(c.wire, req::ExecuteCommand, p);
}

// Helix accepts a stream of JSON values following the command. An array
// is one argument, even when it is the only value in the stream.
fn workspace_arguments(raw: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    out.push('[');
    var pos = json::skip_space(raw,0);
    var first = true;
    while pos < raw.len {
        if !first { out.push(','); }
        first = false;
        if !rpc::stream_value(raw,pos,out,err,"'lsp-workspace-command': failed to parse arguments: ") {
            return false;
        }
        pos = json::skip_space(raw,pos);
    }
    out.push(']');
    true
}

// helix-term/src/ui/mod.rs language-server prompt completers. Keep the
// language's provider order and let the prompt rank names against its query.
fn prompt_name(name: const u8[:], out: u8[>..]&) {
    if name.len > 0 { token_list::add(out,name); }
}

fn prompt_names(kind: const u8[:], out: u8[>..]&) {
    if kind == "configured_language_servers" {
        configured_names(out);
        return;
    }
    for c in connections {
        if !c.client.focused || c.wire.handle <= 0 { continue; }
        if kind == "active_language_servers" { prompt_name(svc_pool::bytes(c.client.name), out); }
        else if kind == "lsp_workspace_command" && c.client.initialized &&
                lsp::has_feature(c.client, "workspace-command") {
            var parsed: json::WireNode[>..] = [];
            var decoded: u8[>..] = [];
            let caps, _ = json::parse(svc_pool::bytes(c.client.capabilities), parsed, decoded);
            let options .= json::member(caps, "executeCommandProvider");
            var cmd .= rpc::first(json::member(options, "commands"));
            while cmd { prompt_name(rpc::text(cmd), out); cmd .= cmd.next; }
        }
    }
}

fn workspace_commands(arg: const u8[:]) {
    var name: u8[>..] = [];
    var problem: u8[>..] = [];
    var pos = 0;
    let token = cmdline::next_token(arg,pos,false,true,name,problem);
    if token.kind == cmdline::TokenKind.Invalid { status(problem,event::Severity.Error); return; }
    let picker = token.kind == cmdline::TokenKind.End;
    if picker { begin_menu("Workspace commands"); }
    var provider = -1;
    var duplicates = false;
    for c, i in connections {
        if !c.client.focused || !c.client.initialized || !lsp::has_feature(c.client, "workspace-command") { continue; }
        var parsed: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let caps, _ = json::parse(svc_pool::bytes(c.client.capabilities), parsed, decoded);
        let options .= json::member(caps, "executeCommandProvider");
        var cmd .= rpc::first(json::member(options, "commands"));
        while cmd {
            if picker {
                add_item(rpc::text(cmd), Item { kind: ItemKind.Execute, provider: c.client.id, .. }, rpc::text(cmd));
            } else if name == rpc::text(cmd) {
                if provider >= 0 { duplicates = true; }
                provider = i;
            }
            cmd .= cmd.next;
        }
    }
    if picker {
        result.empty_menu = menu_count() == 0;
        return;
    }
    if provider < 0 || duplicates {
        var message: u8[>..] = [];
        format(message, "`", name, if duplicates {
            "` supported by multiple language servers"
        } else { "` is not supported for any language server" });
        status(message);
        return;
    }
    var values: u8[>..] = [];
    if pos < arg.len && !workspace_arguments(arg[pos+1..], values, problem) {
        status(problem,event::Severity.Error);
        return;
    }
    execute_payload(connections[provider],name,values);
}

fn action_picker(c: Connection, items: json::WireNode?) {
    var choices = Actions {};
    append_actions(c, items, choices);
    display_actions(choices);
}

fn perform_action(c: Connection, action: json::WireNode?) {
    let changes .= json::member(action, "edit");
    if rpc::nonnull(changes) { let _ = workspace_edit(c, changes); }
    let command .= json::member(action, "command");
    if rpc::object(command) {
        execute(c, rpc::string(command, "command"), json::member(command, "arguments"));
    } else { execute(c, rpc::text(command), json::member(action, "arguments")); }
}

// helix-term/src/handlers/document_highlight.rs. Automatic and explicit
// requests use the same LSP method but only the latter changes selections.
fn clear_highlights() {
    if highlight_windows.len == 0 { return; }
    for win in highlight_windows { cancel_highlight(win); }
    remove_highlights();
    event::request_redraw(redraw);
}

fn poll_highlights() {
    if !auto_highlight || !lsp_enabled || foreground < 0 { return; }
    let at = clamp(focus_cursor, 0, buffer.length);
    var index = highlight_window(foreground, focus_view);
    let chosen = document_provider(foreground, req::DocumentHighlightRequest);
    if chosen >= 0 {
        let c = connections[chosen];
        if index < 0 {
            index = highlight_windows.len;
            highlight_windows.push(HighlightWindow { document: foreground, view: focus_view, provider: c.client.id, .. });
        }
        let win .= highlight_windows[index];
        if win.cursor == at && win.version == buffer.version && win.provider == c.client.id { return; }
        cancel_highlight(win);
        if win.provider != c.client.id {
            svc_pool::release(highlight_ranges, win.ranges);
            event::request_redraw(redraw);
        }
        var params: u8[>..] = [];
        request_params(c, req::DocumentHighlightRequest, "", at, at, at, params, true);
        send_changes(c);
        // Zero is reserved for explicit reference selections. The default
        // headless view has ID -1 and therefore uses context 1.
        let meta = rpc::Request { version: buffer.version, cursor: at, context: focus_view + 2, target: foreground, .. };
        win.pending = rpc::request(c.wire, req::DocumentHighlightRequest, params, meta);
        win.provider = c.client.id;
        win.version = buffer.version;
        win.cursor = at;
        if win.pending <= 0 {
            svc_pool::release(highlight_ranges, win.ranges);
            event::request_redraw(redraw);
        }
        return;
    }
    if index >= 0 {
        let win .= highlight_windows[index];
        cancel_highlight(win);
        win.pending = 0;
        win.version = -1;
        if win.ranges.len > 0 { event::request_redraw(redraw); }
        svc_pool::release(highlight_ranges, win.ranges);
    }
}

fn initializing() -> bool {
    for c in connections {
        if c.client.focused && c.wire.handle > 0 && !c.client.initialized && !c.client.rejected { return true; }
    }
    false
}

fn language_command(name: const u8[:], arg: const u8[:], cursor: i64, start: i64, end: i64) -> bool {
    if name == "lsp-restart" || name == "lsp-stop" {
        let restart = name == "lsp-restart";
        if restart && foreground >= 0 && !documents[foreground].servers {
            status("'lsp-restart': Workspace is not trusted. Run \x60:workspace-trust\x60 to enable language servers.", event::Severity.Error);
            return true;
        }
        var selected: u8[>..] = [];
        if !select_servers(arg, restart, selected) || selected.len == 0 { return true; }
        deferred.version = -1;
        var at = 0;
        while at < selected.len {
            let id = token_list::next(selected,at);
            if restart { unblock_provider(id); }
            else { block_provider(id); }
        }
        for c in connections {
            if matches_server(selected, svc_pool::bytes(c.client.name)) { abandon_replies(c); }
        }
        close_connections(connections, selected);
        if restart { start_servers(selected, true, arg.len > 0); }
        return true;
    }
    if name == "syntax_symbol_picker" || name == "syntax_workspace_symbol_picker" {
        cancel_symbol_query();
        syntax_picker(name == "syntax_workspace_symbol_picker", "Syntax tree is not available on this buffer");
        return true;
    }
    if name == "format_selections" && buffer.ranges.len > 1 {
        status("format_selections only supports a single selection for now", event::Severity.Error);
        return true;
    }
    let method = method_for(name);
    if method.len == 0 { return false; }
    if method == req::Completion {
        cancel_completion();
        completion_request = CompletionTrigger { buffer.version, focus_view, cursor, cursor };
    }
    if method == req::Rename && rename_target.provider > 0 {
        submit_rename(arg, cursor, start, end);
        return true;
    }
    if method == req::Rename && arg.len == 0 { status("Expected new symbol name"); return true; }
    if method == req::PrepareRenameRequest {
        if prepare_rename(cursor, start, end) { return true; }
    } else if method != req::ExecuteCommand {
        var providers: Connection[>..] = [];
        for c in connections {
            if !lsp::supports(c.client, method) { continue; }
            providers.push(c);
            if !multiple(method) { break; }
        }
        if providers.len > 0 {
            if method == req::WorkspaceSymbolRequest && arg.len == 0 {
                cancel_symbol_query();
                start_workspace_symbols();
                return true;
            }
            discard_group(method);
            let auto = name == "auto_completion";
            let local = method == req::Completion && background_completion;
            let words = local && words_enabled() && (if auto {
                long_word(snapshot_text(), cursor, word_threshold())
            } else { cursor > 0 && typed_letters(snapshot_text(), cursor, 1) });
            let paths = local && paths_enabled() && find(completion::path_prefix(snapshot_text(), cursor), "/") >= 0;
            var group = 0;
            if providers.len > 1 || words || paths { group = next_group; next_group++; }
            var sent = 0;
            for c in providers {
                if send_request(c, method, arg, cursor, start, end, name == "auto_completion", group) { sent++; }
            }
            if sent == 0 { status("Language server unavailable"); }
            else if method == req::Completion && group > 0 { start_completion_group(group, cursor, auto, words, paths); }
            return true;
        }
    }
    // As in Helix, a server that is still starting provides no completions.
    // Words and paths are available at once.
    if method != req::Completion && initializing() {
        deferred.name.clear();
        deferred.name.append(name);
        deferred.arg.clear();
        deferred.arg.append(arg);
        deferred.cursor = cursor;
        deferred.start = start;
        deferred.end = end;
        deferred.version = buffer.version;
        return true;
    }
    if method == req::ExecuteCommand { workspace_commands(arg); }
    else if method == req::Completion { complete(null, cursor, name == "auto_completion"); }
    else if method == req::HoverRequest { status("No configured language server supports hover", event::Severity.Error); }
    else if method == req::SignatureHelpRequest {
        status("No configured language server supports signature-help", event::Severity.Error);
    }
    else if method == req::CodeActionRequest {
        status("No configured language server supports code actions", event::Severity.Error);
    }
    else if method == req::PrepareRenameRequest { status("No configured language server supports symbol renaming", event::Severity.Error); }
    else if method == req::RangeFormatting { status("No configured language server supports range formatting", event::Severity.Error); }
    else if method == req::Formatting {
        status("'format': A formatter isn't available, and no language server provides formatting capabilities", event::Severity.Error);
    }
    else if location_error(method) { return true; }
    else if name == "lsp_or_syntax_symbol_picker" || name == "lsp_or_syntax_workspace_symbol_picker" {
        cancel_symbol_query();
        syntax_picker(name == "lsp_or_syntax_workspace_symbol_picker",
                      "No language server supporting document symbols or syntax info available");
    } else if method == req::DocumentSymbolRequest {
        status("No configured language server supports document symbols", event::Severity.Error);
    } else if method == req::WorkspaceSymbolRequest {
        status("No configured language server supports workspace symbols", event::Severity.Error);
    } else {
        var message: u8[>..] = [];
        format(message, "No configured language server supports ", lsp::feature(method));
        status(message, event::Severity.Error);
    }
    true
}

fn resume_command() {
    if deferred.version == buffer.version && !initializing() && !busy() {
        deferred.version = -1;
        var name: u8[>..] = [];
        var arg: u8[>..] = [];
        name.append(deferred.name);
        arg.append(deferred.arg);
        let _ = language_command(name, arg, deferred.cursor, deferred.start, deferred.end);
    }
}
