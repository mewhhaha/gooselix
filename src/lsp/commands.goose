// helix-term/src/commands/lsp.rs and the LSP commands in commands/typed.rs.
namespace svc;

import lsp.groups;
import lsp.links;
import core.textobject;

namespace req = lsp_request;

root struct Deferred {
    name: u8[>..] = [], arg: u8[>..] = [],
    cursor: i64 = 0, start: i64 = 0, end: i64 = 0, version: i64 = -1,
}

var deferred = Deferred {};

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
        if ch.len > 0 && ends_with(buffer.text[..cursor], ch) { return ch; }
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
    if !enabled || cursor < 0 || cursor > buffer.text.len { cancel_signature(); return; }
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

fn trigger_character(c: Connection, cursor: i64) -> const u8[:] {
    for ch in split(svc_pool::bytes(c.client.triggers), '\x00') {
        if ch.len > 0 && ends_with(buffer.text[..cursor], ch) { return ch; }
    }
    ""
}

fn completion_trigger(cursor: i64, min_length: i64) -> bool {
    if cursor <= 0 || cursor > buffer.text.len { return false; }
    var server = false;
    for c in connections {
        if !c.client.focused || !c.client.initialized || !lsp::has_feature(c.client, "completion") { continue; }
        if trigger_character(c, cursor).len > 0 { return true; }
        if !server && lsp::supports(c.client, req::Completion) { server = true; }
    }
    if paths_enabled() && find(completion::path_prefix(buffer.text, cursor), "/") >= 0 { return true; }
    if !server && !words_enabled() { return false; }
    let needed = if server { min_length } else { max(min_length, word_threshold()) };
    enough_words(buffer.text, cursor, needed)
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
    request_params(c, method, arg, cursor, start, end, params, auto, incomplete);
    send_changes(c);
    let target = if method == req::Formatting || method == req::RangeFormatting { foreground } else { -1 };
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
// remain local. Only servers returning isIncomplete receive a new request.
fn refilter_completion(cursor: i64, waiting: bool = false) -> bool {
    if !change_filter(cursor,waiting) { return false; }
    let fresh = hx::fragment(buffer.text, completion::word_edit(buffer.text, cursor));
    render_completions(cursor, fresh.len > filter_text.len);
    if menu.items.len == 0 && !awaiting_words() { return false; }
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
    if hx::next_char(buffer.text, target.start) < target.end { return buffer.text[target.start..target.end]; }
    let range = hx::textobject_word(buffer.text, hx::point(target.cursor), false, false);
    return hx::fragment(buffer.text, range);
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

fn prepared(c: Connection, value: json::Node?) {
    if !rename_target.pending || rename_target.provider != c.client.id ||
       rename_target.version != buffer.version { return; }
    rename_target.pending = false;
    if !rpc::nonnull(value) {
        status("lsp did not respond to prepare rename request", event::Severity.Error);
        return;
    }
    let placeholder, ok = json::as_string(json::member(value, "placeholder"));
    if ok { rename_prompt(placeholder); return; }
    if rpc::enabled(value, "defaultBehavior") { rename_prompt(rename_word()); return; }
    let range = lsp::lsp_range_to_range(current_document(c), lsp::read_range(value));
    if range.anchor < 0 || range.head < 0 || !rpc::object(json::member(value, "start")) {
        status("lsp sent invalid selection range for rename", event::Severity.Error);
        return;
    }
    rename_prompt(hx::fragment(buffer.text, range));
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

fn execute(c: Connection, command: const u8[:], args: json::Node?) {
    if command.len == 0 { return; }
    var p: u8[>..] = [];
    p.append("{\"command\":");
    json::format_string(p, command);
    if rpc::array(args) { p.append(",\"arguments\":"); rpc::value(p, args); }
    p.push('}');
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
fn workspace_arguments(raw: const u8[:], out: u8[>..]&) -> bool {
    var reader = json::reader(raw);
    out.push('[');
    var first = true;
    loop {
        reader.pos = json::skip_space(raw, reader.pos);
        if reader.pos >= raw.len { break; }
        let start = reader.pos;
        json::skip(reader);
        if reader.error.len > 0 || reader.pos == start { return false; }
        if !first { out.push(','); }
        first = false;
        out.append(raw[start..reader.pos]);
    }
    out.push(']');
    true
}

// helix-term/src/ui/mod.rs language-server prompt completers. Keep the
// language's provider order and let the prompt rank names against its query.
fn prompt_name(name: const u8[:], out: u8[>..]&) {
    if name.len == 0 || find(name, "\n") >= 0 || find(name, "\r") >= 0 { return; }
    if out.len > 0 { out.push('\n'); }
    out.append(name);
}

fn prompt_names(kind: const u8[:], out: u8[>..]&) {
    if kind == "configured_language_servers" {
        var names: u8[>..] = [];
        configured_names(names);
        for name in split(names, '\x00') { prompt_name(name, out); }
        return;
    }
    for c in connections {
        if !c.client.focused || c.wire.handle <= 0 { continue; }
        if kind == "active_language_servers" { prompt_name(svc_pool::bytes(c.client.name), out); }
        else if kind == "lsp_workspace_command" && c.client.initialized &&
                lsp::has_feature(c.client, "workspace-command") {
            var parsed: json::Node[>..] = [];
            var decoded: u8[>..] = [];
            let caps, _ = json::parse(svc_pool::bytes(c.client.capabilities), parsed, decoded);
            let options .= json::member(caps, "executeCommandProvider");
            var cmd .= rpc::first(json::member(options, "commands"));
            while cmd { prompt_name(rpc::text(cmd), out); cmd .= cmd.next; }
        }
    }
}

fn workspace_commands(arg: const u8[:]) {
    let split_at = find(arg, " ");
    let name = if split_at < 0 { arg } else { arg[..split_at] };
    if name.len == 0 { begin_menu("Workspace commands"); }
    var provider = -1;
    var duplicates = false;
    for c, i in connections {
        if !c.client.focused || !c.client.initialized || !lsp::has_feature(c.client, "workspace-command") { continue; }
        var parsed: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let caps, _ = json::parse(svc_pool::bytes(c.client.capabilities), parsed, decoded);
        let options .= json::member(caps, "executeCommandProvider");
        var cmd .= rpc::first(json::member(options, "commands"));
        while cmd {
            if name.len == 0 {
                add_item(rpc::text(cmd), Item { kind: ItemKind.Execute, provider: c.client.id, .. }, rpc::text(cmd));
            } else if name == rpc::text(cmd) {
                if provider >= 0 { duplicates = true; }
                provider = i;
            }
            cmd .= cmd.next;
        }
    }
    if name.len == 0 {
        result.empty_menu = menu.items.len == 0;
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
    if split_at < 0 { execute(connections[provider], name, null); return; }
    var values: u8[>..] = [];
    if !workspace_arguments(arg[split_at + 1..], values) {
        status("Failed to parse arguments", event::Severity.Error);
        return;
    }
    var nodes: json::Node[>..] = [];
    var strings: u8[>..] = [];
    let args, err = json::parse(values, nodes, strings);
    if err.len > 0 { status(err, event::Severity.Error); return; }
    if rpc::first(args) == null { execute(connections[provider], name, null); }
    else { execute(connections[provider], name, args); }
}

fn action_picker(c: Connection, items: json::Node?) {
    var choices: Action[>..] = [];
    append_actions(c.client.id, items, choices);
    display_actions(choices);
}

fn perform_action(c: Connection, action: json::Node?) {
    let changes .= json::member(action, "edit");
    if rpc::nonnull(changes) && !workspace_edit(c, changes) {
        status("Failed to apply workspace edit", event::Severity.Error);
        return;
    }
    let command .= json::member(action, "command");
    if rpc::object(command) {
        execute(c, rpc::string(command, "command"), json::member(command, "arguments"));
    } else { execute(c, rpc::text(command), json::member(action, "arguments")); }
}

// helix-term/src/handlers/document_highlight.rs. Automatic and explicit
// requests use the same LSP method but only the latter changes selections.
var document_highlights: hx::Range[>..] = [];
var highlight_cursor: i64 = -1;
var highlight_provider: i64 = -1;
var highlight_version: i64 = -1;

fn clear_highlights() {
    if document_highlights.len > 0 { event::request_redraw(redraw); }
    document_highlights.clear();
    highlight_provider = -1;
    highlight_cursor = -1;
    highlight_version = -1;
}

fn poll_highlights() {
    if !auto_highlight || !lsp_enabled || foreground < 0 { return; }
    let at = clamp(focus_cursor, 0, buffer.text.len);
    if at == highlight_cursor && highlight_version == buffer.version {
        for c in connections {
            if c.client.id == highlight_provider && c.client.initialized && c.client.focused { return; }
        }
    }
    clear_highlights();
    for c in connections {
        if !lsp::supports(c.client, req::DocumentHighlightRequest) { continue; }
        if send_request(c, req::DocumentHighlightRequest, "", at, at, at, true) {
            highlight_cursor = at;
            highlight_provider = c.client.id;
            highlight_version = buffer.version;
        }
        break;
    }
}

fn receive_highlights(c: Connection, value: json::Node?, cursor: i64) {
    if !auto_highlight || cursor != highlight_cursor || highlight_version != buffer.version ||
       c.client.id != highlight_provider { return; }
    document_highlights.clear();
    var item .= rpc::first(value);
    while item {
        let r = lsp::lsp_range_to_range(current_document(c), lsp::read_range(json::member(item, "range")));
        if r.anchor >= 0 {
            let end = if r.head == r.anchor { hx::next_grapheme(buffer.text, r.head) } else { r.head };
            if end > r.anchor { document_highlights.push(hx::range(r.anchor, end)); }
        }
        item .= item.next;
    }
    sort(document_highlights) { a, b => a.anchor < b.anchor || (a.anchor == b.anchor && a.head < b.head) };
    var n = 0;
    for r in document_highlights {
        if n > 0 && document_highlights[n - 1].head >= r.anchor {
            document_highlights[n - 1].head = max(document_highlights[n - 1].head, r.head);
        } else { document_highlights[n] = r; n++; }
    }
    document_highlights.pop_n(document_highlights.len - n);
    event::request_redraw(redraw);
}

fn select_references(c: Connection, items: json::Node?, cursor: i64) {
    var item .= rpc::first(items);
    while item {
        let r = lsp::lsp_range_to_range(current_document(c), lsp::read_range(json::member(item, "range")));
        if r.anchor >= 0 && r.head >= 0 {
            if cursor >= hx::lo(r) && cursor < hx::hi(r) { result.primary = result.selections.len; }
            select(r);
        }
        item .= item.next;
    }
}

fn initializing() -> bool {
    for c in connections { if c.client.focused && c.wire.handle > 0 && !c.client.initialized { return true; } }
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
        for id in split(selected, '\x00') {
            if id.len == 0 { continue; }
            if restart { unblock_provider(id); }
            else { block_provider(id); }
        }
        close_connections(connections, selected);
        if restart { start_servers(selected, true, arg.len > 0); }
        return true;
    }
    if name == "syntax_symbol_picker" || name == "syntax_workspace_symbol_picker" {
        cancel_symbol_query();
        syntax_picker(name == "syntax_workspace_symbol_picker");
        return true;
    }
    if name == "format_selections" && buffer.ranges.len > 1 {
        status("format_selections only supports a single selection for now", event::Severity.Error);
        return true;
    }
    let method = method_for(name);
    if method.len == 0 { return false; }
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
            var group = 0;
            if providers.len > 1 { group = next_group; next_group++; }
            var sent = 0;
            for c in providers {
                if send_request(c, method, arg, cursor, start, end, name == "auto_completion", group) { sent++; }
            }
            if sent == 0 { status("Language server unavailable"); }
            return true;
        }
    }
    if initializing() {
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
        syntax_picker(name == "lsp_or_syntax_workspace_symbol_picker");
    } else if method == req::DocumentSymbolRequest {
        status("No configured language server supports document symbols", event::Severity.Error);
    } else if method == req::WorkspaceSymbolRequest {
        status("No configured language server supports workspace symbols", event::Severity.Error);
    } else {
        var message: u8[>..] = [];
        format(message, "No configured language server supports ", method);
        status(message, event::Severity.Warning);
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
