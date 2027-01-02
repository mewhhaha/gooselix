// helix-term/src/commands/lsp.rs and the LSP commands in commands/typed.rs.
namespace svc;

import lsp.groups;
import lsp.links;
import core.textobject;
import core.command_line;
import stdx.token_list;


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
    discard_group(lsp::Method.Completion);
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            let preview = r.method == lsp::Method.ResolveCompletionItem && r.purpose == rpc::Purpose.Automatic;
            if preview || r.method == lsp::Method.Completion {
                let _ = rpc::cancel(c.wire, r.id);
            } else { i++; }
        }
    }
}

fn initial_request(r: rpc::Request) -> bool {
    r.method == lsp::Method.Completion && r.purpose != rpc::Purpose.Refill
}

fn awaiting(method: lsp::Method) -> bool {
    for c in connections {
        for r in rpc::pending(c.wire) { if r.method == method { return true; } }
    }
    false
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

// An automatic request starts some time after its trigger. Deleting a part
// of the word keeps it running until the text before the trigger changes.
fn completion_origin(cursor: i64) {
    completion_request.trigger = min(completion_request.trigger, cursor);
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
       completion_request.view != viewpoint.view || completion_request.cursor != viewpoint.cursor) {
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

fn signature_trigger(c: Connection, cursor: i64) -> const u8[:] {
    for ch in split(svc_pool::bytes(c.client.signature_triggers), '\x00') {
        if ch.len > 0 && ends_with(snapshot_through(cursor)[..cursor], ch) { return ch; }
    }
    ""
}

fn cancel_signature() {
    if signature.provider == 0 { return; }
    // A running request stays. The next one replaces it, and its answer is
    // ignored unless Insert mode is active again.
    if signature.active { result.dismiss_signature = true; event::request_redraw(redraw); }
    signature = Signature {};
}

fn signature_context(cursor: i64, enabled: bool, show_docs: bool = true, visible: bool = false) {
    preferences.signature_docs = show_docs;
    if !enabled || cursor < 0 || cursor > buffer.length { cancel_signature(); return; }
    for c in connections {
        if !lsp::supports(c.client, lsp::Method.SignatureHelp) { continue; }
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
            signature.pending = send_request(c, lsp::Method.SignatureHelp, "", cursor, cursor, cursor, rpc::Purpose.Automatic);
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
        if ch.len > 0 && ends_with(snapshot_through(cursor)[..cursor], ch) { return ch; }
    }
    ""
}

// A character before the cursor that asks for completions by itself.
fn completion_character(cursor: i64) -> bool {
    if cursor <= 0 || cursor > buffer.length { return false; }
    for c in connections {
        if !c.client.focused || !c.client.initialized ||
           !lsp::has_feature(c.client.features, lsp::Feature.Completion) { continue; }
        if trigger_character(c, cursor).len > 0 { return true; }
    }
    snapshot_through(cursor)[cursor-1] == '/' && paths_enabled()
}

fn request_params(c: Connection, method: lsp::Method, arg: const u8[:],
                  cursor: i64, start: i64, end: i64, p: u8[>..]&, purpose: rpc::Purpose = rpc::Purpose.Command) {
    if method == lsp::Method.WorkspaceSymbol {
        p.append("{\"query\":");
        json::format_string(p, arg);
        p.push('}');
        return;
    }
    let doc = current_document(c);
    lsp::text_document(p, buffer.uri);
    p.push('}');
    match method {
        DocumentSymbol => {},
        CodeAction => {
            write_span(p, doc, start, end);
            p.append(",\"context\":{\"triggerKind\":1,\"diagnostics\":[");
            diagnostic_context(c, start, end, p);
            p.append("]}");
        },
        Formatting => { write_formatting(c, p); },
        RangeFormatting => {
            write_span(p, doc, start, end);
            write_formatting(c, p);
        },
        _ => {
            p.append(",\"position\":");
            lsp::write_position(p, lsp::pos_to_lsp_pos(doc, cursor));
        },
    }
    match method {
        References => {
            p.append(",\"context\":{\"includeDeclaration\":");
            json::format_bool(p, preferences.declarations);
            p.push('}');
        },
        Completion => { write_completion_context(p, trigger_character(c, cursor), purpose); },
        Rename => {
            p.append(",\"newName\":");
            json::format_string(p, arg);
        },
        _ => {},
    }
    p.push('}');
}

fn write_span(p: u8[>..]&, doc: lsp::Document, start: i64, end: i64) {
    p.append(",\"range\":");
    lsp::write_range(p, lsp::range_to_lsp_range(doc, hx::range(start, end)));
}

fn write_formatting(c: Connection, p: u8[>..]&) {
    p.append(",\"options\":");
    lsp::formatting_options(c.client, buffer.tab_width, buffer.spaces, p);
}

fn write_completion_context(p: u8[>..]&, trigger: const u8[:], purpose: rpc::Purpose) {
    if purpose == rpc::Purpose.Refill { p.append(",\"context\":{\"triggerKind\":3}"); }
    else if purpose == rpc::Purpose.Automatic && trigger.len > 0 {
        p.append(",\"context\":{\"triggerKind\":2,\"triggerCharacter\":");
        json::format_string(p, trigger);
        p.push('}');
    } else { p.append(",\"context\":{\"triggerKind\":1}"); }
}

fn send_request(c: Connection, method: lsp::Method, arg: const u8[:],
                cursor: i64, start: i64, end: i64, purpose: rpc::Purpose = rpc::Purpose.Command, group: i64 = 0) -> bool {
    var params: u8[>..] = [];
    if method == lsp::Method.DocumentHighlight { focus(cursor, start, end, viewpoint.view); }
    request_params(c, method, arg, cursor, start, end, params, purpose);
    send_changes(c);
    let formatting = method == lsp::Method.Formatting || method == lsp::Method.RangeFormatting;
    let target = if formatting || method == lsp::Method.Rename { foreground } else { -1 };
    // As in Helix, the answers to most commands are all used, in the order
    // in which they arrive. These three only keep their latest request.
    let latest = match method { Completion => true, SignatureHelp => true, WorkspaceSymbol => true, _ => false };
    var i = 0;
    while latest && i < c.wire.pending.len {
        let r = rpc::pending(c.wire)[i];
        if r.method != method || r.save { i++; continue; }
        let typing = method == lsp::Method.Completion && purpose != rpc::Purpose.Command;
        if typing && r.purpose == rpc::Purpose.Command { return false; }
        let _ = rpc::cancel(c.wire, r.id);
    }
    let subject = if method == lsp::Method.WorkspaceSymbol { symbol_search.generation }
                  else if method == lsp::Method.DocumentSymbol { remember_outline(buffer.uri) } else { 0 };
    let meta = rpc::Request { purpose: purpose, subject: subject, version: buffer.version, cursor: cursor,
                              generation: group, target: target, .. };
    return rpc::request(c.wire, method, params, meta) > 0;
}

// Called after editing an unselected completion's filter. Complete lists
// remain local. Only servers returning isIncomplete receive a new request,
// and none does if the edit left the filter alone.
fn refilter_completion(cursor: i64, waiting: bool = false) -> bool {
    var before: u8[>..] = [];
    before.append(filter.text);
    if !change_filter(cursor, waiting) { return false; }
    if !awaiting_completion() { completion_request = CompletionTrigger { buffer.version, viewpoint.view, cursor, cursor }; }
    render_completions(cursor, filter.text.len > before.len);
    if menu_count() == 0 && !awaiting_local_completion() { return false; }
    if filter.text == before { return true; }
    for queue in completion_queues {
        if !queue.incomplete { continue; }
        let provider = queue.provider;
        for c in connections {
            if c.client.id == provider && lsp::supports(c.client, lsp::Method.Completion) {
                let _ = send_request(c, lsp::Method.Completion, "", cursor, cursor, cursor, rpc::Purpose.Refill);
            }
        }
    }
    true
}

// A paste or a deletion ahead of the cursor leaves an open menu as it is.
// Its rows now replace the pasted text as well, just like text typed since
// the response.
fn hold_completion(cursor: i64) -> bool {
    if !filter_active() || cursor <= 0 || cursor > buffer.length || !advance_shifts(cursor) { return false; }
    for &item in menu.items {
        if item.end == filter.cursor { item.end = cursor; }
        item.index = cursor;
    }
    filter.cursor = cursor;
    filter.version = buffer.version;
    menu.version = buffer.version;
    true
}

fn workspace_query(pattern: const u8[:], paste: bool = false) {
    if !menu.dynamic_symbols || menu.version != buffer.version || pattern == symbol_search.query { return; }
    symbol_search.generation++;
    symbol_search.query.clear();
    symbol_search.query.append(pattern);
    cancel_symbol_query();
    event::schedule(symbol_search.due, rpc::now(), if paste { 0 } else if menu.syntax_search { 275 } else { 100 });
}

fn cancel_symbol_query() {
    if scan.running { cancel_tag_query(); }
    event::dismiss(symbol_search.due);
    if !symbol_search.pending { return; }
    symbol_search.pending = false;
    discard_group(lsp::Method.WorkspaceSymbol);
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            if r.method == lsp::Method.WorkspaceSymbol && r.purpose == rpc::Purpose.Query { let _ = rpc::cancel(c.wire, r.id); }
            else { i++; }
        }
    }
}

fn suspend_tags() {
    let restart = scan.running;
    stop_tags();
    reap_tags(true);
    if restart { event::schedule(symbol_search.due, rpc::now(), 0); }
}

fn poll_symbols() {
    if tag_search.retiring.len > 0 { reap_tags(false); }
    let current = querying_symbols();
    if (!current || !menu.syntax_search) && (scan.workspace.len > 0 || tag_channel.pid > 0) { stop_tags(); }
    if !current { cancel_symbol_query(); return; }
    if busy() { return; }
    if menu.syntax_search {
        if event::due(symbol_search.due, rpc::now()) { start_tags(symbol_search.query); }
        if scan.running { advance_tags(); }
        return;
    }
    if !event::due(symbol_search.due, rpc::now()) { return; }
    var providers: Connection[>..] = [];
    for c in connections {
        if lsp::supports(c.client, lsp::Method.WorkspaceSymbol) { providers.push(c); }
    }
    var group = 0;
    if providers.len > 1 { group = next_group; next_group++; }
    symbol_search.pending = true;
    var query: u8[>..] = [];
    query.append(symbol_search.query);
    var sent = 0;
    for c in providers {
        if send_request(c, lsp::Method.WorkspaceSymbol, query, 0, 0, 0, rpc::Purpose.Query, group) { sent++; }
    }
    if sent == 0 {
        begin_symbols(true, true);
        finish_symbols();
    }
}

fn rename_prompt(text: const u8[:]) {
    result.ask = Ask.Value { Command.Rename };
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
        if !lsp::supports(c.client, lsp::Method.Rename) { continue; }
        if fallback < 0 { fallback = i; }
        if c.client.prepare_rename { fallback = i; break; }
    }
    if fallback < 0 { return false; }
    let c = connections[fallback];
    rename_target = RenameTarget { c.client.id, buffer.version, cursor, start, end, c.client.prepare_rename };
    if c.client.prepare_rename {
        if !send_request(c, lsp::Method.PrepareRename, "", cursor, start, end) {
            rename_target = RenameTarget {};
            status("Language server unavailable", event::Severity.Error);
        } else { rename_target.request = c.wire.seq; }
    } else { rename_prompt(rename_word()); }
    true
}

// At most one outstanding preparation can open a prompt.
fn preparing_rename(c: Connection, r: rpc::Request) -> bool {
    if !rename_target.pending || rename_target.provider != c.client.id || rename_target.request != r.id ||
       rename_target.version != buffer.version { return false; }
    rename_target.pending = false;
    true
}

fn prepared(c: Connection, r: rpc::Request, value: json::WireNode?) {
    if !preparing_rename(c, r) { return; }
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
        if c.client.id != target.provider || !lsp::supports(c.client, lsp::Method.Rename) { continue; }
        if send_request(c, lsp::Method.Rename, arg, cursor, start, end) { return; }
    }
    status("Rename language server is no longer available", event::Severity.Error);
}

fn execute(c: Connection, command: const u8[:], args: json::WireNode?) {
    if command.len == 0 { return; }
    var raw: u8[>..] = [];
    if rpc::array(args) { rpc::value(raw, args); }
    execute_payload(c, command, raw);
}

fn execute_payload(c: Connection, command: const u8[:], args: const u8[:]) {
    var p: u8[>..] = [];
    p.append("{\"command\":");
    json::format_string(p, command);
    p.append(",\"arguments\":");
    p.append(if args.len > 0 { args } else { "[]" });
    p.push('}');
    if !lsp::offers(c.client, lsp::Method.ExecuteCommand) {
        status("Language server does not support executing commands", event::Severity.Error);
        return;
    }
    if has_workspace_edits() {
        result.command_provider = c.client.id;
        result.after_command.append(p);
        return;
    }
    send_changes(c);
    let _ = rpc::request(c.wire, lsp::Method.ExecuteCommand, p);
}

// Helix accepts a stream of JSON values following the command. An array
// is one argument, even when it is the only value in the stream.
fn workspace_arguments(raw: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    out.push('[');
    var pos = json::skip_space(raw, 0);
    var first = true;
    while pos < raw.len {
        if !first { out.push(','); }
        first = false;
        if !rpc::stream_value(raw, pos, out, err, "'lsp-workspace-command': failed to parse arguments: ") {
            return false;
        }
        pos = json::skip_space(raw, pos);
    }
    out.push(']');
    true
}

// helix-term/src/ui/mod.rs language-server prompt completers. Keep the
// language's provider order and let the prompt rank names against its query.
fn prompt_name(name: const u8[:], out: u8[>..]&) {
    if name.len > 0 { token_list::add(out, name); }
}

fn prompt_names(kind: keys::Completer, out: u8[>..]&) {
    if kind == keys::Completer.ConfiguredServers {
        configured_names(out);
        return;
    }
    for c in connections {
        if !c.client.focused || !rpc::attached(c.wire) { continue; }
        if kind == keys::Completer.ActiveServers { prompt_name(svc_pool::bytes(c.client.name), out); }
        else if kind == keys::Completer.WorkspaceCommand && c.client.initialized &&
                lsp::has_feature(c.client.features, lsp::Feature.WorkspaceCommand) {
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
    let token = cmdline::next_token(arg, pos, false, true, name, problem);
    if token.kind == cmdline::TokenKind.Invalid { status(problem, event::Severity.Error); return; }
    let picker = token.kind == cmdline::TokenKind.End;
    if picker { begin_menu(pick::Table.WorkspaceCommands); }
    var provider = -1;
    var duplicates = false;
    for c, i in connections {
        if !c.client.focused || !c.client.initialized ||
           !lsp::has_feature(c.client.features, lsp::Feature.WorkspaceCommand) { continue; }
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
        status(problem, event::Severity.Error);
        return;
    }
    execute_payload(connections[provider], name, values);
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

fn request_highlights(v: ViewCursor&) {
    let doc = documents[v.document];
    var index = highlight_window(v.document, v.view);
    let chosen = document_provider(v.document, lsp::Method.DocumentHighlight);
    if chosen < 0 {
        if index < 0 { return; }
        let win .= highlight_windows[index];
        cancel_highlight(win);
        win.pending = 0;
        if win.ranges.len > 0 { event::request_redraw(redraw); }
        svc_pool::release(highlight_ranges, win.ranges);
        return;
    }
    let c = connections[chosen];
    if index < 0 {
        index = highlight_windows.len;
        highlight_windows.push(HighlightWindow { document: v.document, view: v.view, provider: c.client.id, .. });
    }
    let win .= highlight_windows[index];
    cancel_highlight(win);
    var starts: i64[>..] = [];
    let snapshot = document_snapshot(v.document, c.client.encoding, starts);
    var params: u8[>..] = [];
    lsp::text_document(params, stored(doc.uri));
    params.append("},\"position\":");
    lsp::write_position(params, lsp::pos_to_lsp_pos(snapshot, min(v.cursor, snapshot.text.len)));
    params.push('}');
    if v.document == foreground { send_changes(c); }
    let meta = rpc::Request { purpose: rpc::Purpose.Automatic, subject: v.view, version: doc.version,
                              cursor: v.cursor, target: v.document, .. };
    win.pending = rpc::request(c.wire, lsp::Method.DocumentHighlight, params, meta);
    win.provider = c.client.id;
    win.version = doc.version;
}

fn poll_highlights() {
    greet_servers();
    for &v in view_cursors {
        if !v.highlight { continue; }
        v.highlight = false;
        if preferences.highlights { request_highlights(v); }
    }
}

fn stop_named_servers(arg: const u8[:]) {
    var selected: u8[>..] = [];
    if !select_servers(arg, false, selected) || selected.len == 0 { return; }
    var at = 0;
    while at < selected.len { block_provider(token_list::next(selected, at)); }
    drop_servers(selected, Leftover.Nothing);
}

fn restart_named_servers(arg: const u8[:]) {
    if foreground >= 0 && !documents[foreground].servers {
        status("'lsp-restart': Workspace is not trusted. Run \x60:workspace-trust\x60 to enable language servers.",
               event::Severity.Error);
        return;
    }
    var selected: u8[>..] = [];
    if !select_servers(arg, true, selected) || selected.len == 0 { return; }
    var at = 0;
    while at < selected.len { unblock_provider(token_list::next(selected, at)); }
    drop_servers(selected, if preferences.servers { Leftover.Marks } else { Leftover.Server });
    restart_servers(selected, arg.len > 0);
}

fn drop_servers(selected: const u8[:], left: Leftover) {
    for c in connections {
        if matches_server(selected, svc_pool::bytes(c.client.name)) { abandon_replies(c); }
    }
    close_connections(connections, selected, left);
}

fn providers_of(method: lsp::Method, out: Connection[>..]&) {
    for c in connections {
        if !lsp::supports(c.client, method) { continue; }
        out.push(c);
        if !multiple(method) { break; }
    }
}

// As in Helix, a server that is still starting provides nothing.
fn ask_servers(method: lsp::Method, missing: const u8[:], cursor: i64, start: i64, end: i64, arg: const u8[:] = "") {
    var providers: Connection[>..] = [];
    providers_of(method, providers);
    if providers.len == 0 { status(missing, event::Severity.Error); return; }
    var group = 0;
    if providers.len > 1 { group = next_group; next_group++; }
    var sent = 0;
    for c in providers { if send_request(c, method, arg, cursor, start, end, rpc::Purpose.Command, group) { sent++; } }
    if sent == 0 { status("Language server unavailable"); }
}

fn request_completion(cursor: i64, start: i64, end: i64, auto: bool) {
    cancel_completion();
    completion_request = CompletionTrigger { buffer.version, viewpoint.view, cursor, cursor };
    var providers: Connection[>..] = [];
    providers_of(lsp::Method.Completion, providers);
    if providers.len == 0 { complete(null, cursor, auto); return; }
    discard_group(lsp::Method.Completion);
    let words = preferences.background && words_enabled() && (if auto {
        long_word(snapshot_through(cursor), cursor, word_threshold())
    } else { cursor > 0 && typed_letters(snapshot_through(cursor), cursor, 1) });
    let paths = preferences.background && paths_enabled() &&
                find(completion::path_prefix(snapshot_through(cursor), cursor), "/") >= 0;
    var group = 0;
    if providers.len > 1 || words || paths { group = next_group; next_group++; }
    let purpose = if auto { rpc::Purpose.Automatic } else { rpc::Purpose.Command };
    var sent = 0;
    for c in providers { if send_request(c, lsp::Method.Completion, "", cursor, start, end, purpose, group) { sent++; } }
    if sent == 0 { status("Language server unavailable"); }
    else if group > 0 { start_completion_group(group, cursor, purpose, words, paths); }
}

fn goto_place(place: Place, cursor: i64, start: i64, end: i64) {
    match place {
        Definition => { ask_servers(lsp::Method.GotoDefinition, "No definition found.", cursor, start, end); },
        Declaration => { ask_servers(lsp::Method.GotoDeclaration, "No declaration found.", cursor, start, end); },
        TypeDefinition => { ask_servers(lsp::Method.GotoTypeDefinition, "No type definition found.", cursor, start, end); },
        Implementation => { ask_servers(lsp::Method.GotoImplementation, "No implementation found.", cursor, start, end); },
    }
}

fn symbol_picker(workspace: bool, from: SymbolSource, cursor: i64, start: i64, end: i64) {
    let method = if workspace { lsp::Method.WorkspaceSymbol } else { lsp::Method.DocumentSymbol };
    var providers: Connection[>..] = [];
    if from != SymbolSource.Syntax { providers_of(method, providers); }
    if providers.len == 0 && from != SymbolSource.Server {
        cancel_symbol_query();
        syntax_picker(workspace, if from == SymbolSource.Syntax { "Syntax tree is not available on this buffer" }
                                 else { "No language server supporting document symbols or syntax info available" });
    } else if providers.len > 0 && workspace {
        cancel_symbol_query();
        start_workspace_symbols();
    } else {
        ask_servers(method, if workspace { "No configured language server supports workspace symbols" }
                            else { "No configured language server supports document symbols" }, cursor, start, end);
    }
}

fn rename(name: const u8[:], cursor: i64, start: i64, end: i64) {
    if rename_target.provider > 0 { submit_rename(name, cursor, start, end); }
    else if name.len == 0 { status("Expected new symbol name"); }
    else { ask_servers(lsp::Method.Rename, "No configured language server supports rename-symbol", cursor, start, end, name); }
}
