// helix-lsp/src/client.rs. All outbound messages share one ordered transport.
namespace lsp;

import lsp.config;
import lsp.transport;
import event.debounce;
import platform.linux;

namespace req = lsp_request;
namespace notify = lsp_notification;

var snippets_enabled = true;

root struct Client {
    id: i64 = 0, focused: bool = true, last_used: i64 = 0, priority: i64 = 0,
    program: u8[>..] = [], arguments: u8[>..] = [], environment: u8[>..] = [],
    name: u8[>..] = [], cwd: u8[>..] = [], folder: u8[>..] = [],
    additional_folders: u8[>..] = [], multiple_folders: bool = false, notify_folders: bool = false,
    settings: u8[>..] = [], project: u8[>..] = [],
    only: u8[>..] = [], excluded: u8[>..] = [],
    capabilities: u8[>..] = [],
    initialized: bool = false,
    uri: u8[>..] = [], previous: u8[>..] = [], version: i64 = -1,
    encoding: OffsetEncoding = OffsetEncoding.Utf16,
    sync_kind: i64 = 1, send_save: bool = true, save_text: bool = false,
    resolve_completion: bool = false,
    resolve_action: bool = false,
    prepare_rename: bool = false,
    links: bool = false, resolve_link: bool = false,
    triggers: u8[>..] = [], signature_triggers: u8[>..] = [],
    identifier: u8[>..] = [],
    hints: bool = false, colors: bool = false, highlights: bool = false,
    diagnostic: bool = false, inter_file: bool = false,
    next_pull: event::Debounce = event::Debounce {},
    next_details: event::Debounce = event::Debounce {},
    all_pulls: event::Debounce = event::Debounce {},
    changed: event::Debounce = event::Debounce {},
}

fn reset(client: Client&) {
    client.focused = true;
    client.project.clear();
    client.program.clear();
    client.arguments.clear();
    client.environment.clear();
    client.name.clear();
    client.cwd.clear();
    client.folder.clear();
    client.additional_folders.clear();
    client.multiple_folders = false;
    client.notify_folders = false;
    client.settings.clear();
    client.only.clear();
    client.excluded.clear();
    client.capabilities.clear();
    client.initialized = false;
    client.uri.clear();
    client.previous.clear();
    client.version = -1;
    client.encoding = OffsetEncoding.Utf16;
    client.sync_kind = 1;
    client.send_save = true;
    client.save_text = false;
    client.resolve_completion = false;
    client.resolve_action = false;
    client.prepare_rename = false;
    client.links = false;
    client.resolve_link = false;
    client.triggers.clear();
    client.signature_triggers.clear();
    client.identifier.clear();
    client.hints = false;
    client.colors = false;
    client.highlights = false;
    client.diagnostic = false;
    client.inter_file = false;
    event::dismiss(client.next_pull);
    event::dismiss(client.next_details);
    event::dismiss(client.all_pulls);
    event::dismiss(client.changed);
}

// helix-lsp/src/client.rs::add_workspace_folder. A server may request the
// complete list even if it explicitly opted out of folder notifications.
fn workspace_entry(uri: const u8[:], out: u8[>..]&) {
    out.append("{\"uri\":");
    json::format_string(out, uri);
    out.append(",\"name\":");
    json::format_string(out, path::basename(uri));
    out.push('}');
}

fn workspace_folders(client: const Client&, out: u8[>..]&) {
    out.push('[');
    var first = true;
    if client.folder.len > 0 {
        workspace_entry(client.folder, out);
        first = false;
    }
    for uri in split(client.additional_folders, '\x00') {
        if uri.len == 0 { continue; }
        if !first { out.push(','); }
        workspace_entry(uri, out);
        first = false;
    }
    out.push(']');
}

fn add_workspace(client: Client&, wire: rpc::Transport&, directory: const u8[:], named: bool) -> bool {
    let primary = directory == client.cwd;
    if primary && (!client.multiple_folders || client.folder.len > 0) { return true; }
    if !client.multiple_folders { return false; }
    if !named { return true; }
    var folder: u8[>..] = [];
    encode_uri(directory, folder);
    if folder.len == 0 { return false; }
    for uri in split(client.additional_folders, '\x00') { if uri == folder { return true; } }
    if client.notify_folders {
        var params: u8[>..] = [];
        params.append("{\"event\":{\"added\":[");
        workspace_entry(folder, params);
        params.append("],\"removed\":[]}}");
        if !rpc::notification(wire, notify::DidChangeWorkspaceFolders, params) { return false; }
    }
    if primary { client.folder.append(folder); }
    else { client.additional_folders.append(folder); client.additional_folders.push(0); }
    true
}

// On trust revocation a multi-root process may still serve another open
// workspace. Remove only the affected root, including the initial folder.
fn remove_workspace(client: Client&, wire: rpc::Transport&, directory: const u8[:]) {
    if !client.multiple_folders || directory.len == 0 { return; }
    var folder: u8[>..] = [];
    encode_uri(directory, folder);
    if client.folder == folder { client.folder.clear(); }
    else {
        var retained: u8[>..] = [];
        for uri in split(client.additional_folders, '\x00') {
            if uri.len == 0 || uri == folder { continue; }
            retained.append(uri);
            retained.push(0);
        }
        if retained.len == client.additional_folders.len { return; }
        client.additional_folders.clear();
        client.additional_folders.append(retained);
    }
    if client.notify_folders {
        var params: u8[>..] = [];
        params.append("{\"event\":{\"added\":[],\"removed\":[");
        workspace_entry(folder, params);
        params.append("]}}");
        let _ = rpc::notification(wire, notify::DidChangeWorkspaceFolders, params);
    }
}

fn initialize(client: const Client&, wire: rpc::Transport&) -> bool {
    var p: u8[>..] = [];
    format(p, "{\"processId\":", unix::hx_pid(), ",\"clientInfo\":{\"name\":\"gooselix\"},\"rootUri\":");
    if client.folder.len > 0 { json::format_string(p, client.folder); }
    else { p.append("null"); }
    p.append(",\"rootPath\":");
    json::format_string(p, client.cwd);
    p.append(",\"workspaceFolders\":");
    workspace_folders(client, p);
    p.append(",\"initializationOptions\":");
    p.append(if client.settings.len > 0 { client.settings[..] } else { "null" });
    p.append(",\"capabilities\":{");
    p.append("\"general\":{\"positionEncodings\":[\"utf-8\",\"utf-32\",\"utf-16\"]},");
    p.append("\"window\":{\"workDoneProgress\":true,\"showDocument\":{\"support\":true}},");
    p.append("\"workspace\":{\"applyEdit\":true,\"configuration\":true,\"workspaceFolders\":true,");
    p.append("\"workspaceEdit\":{\"documentChanges\":true,\"resourceOperations\":[\"create\",\"rename\",\"delete\"]},\"diagnostics\":{\"refreshSupport\":true},");
    p.append("\"inlayHint\":{\"refreshSupport\":true},");
    p.append("\"fileOperations\":{\"willCreate\":true,\"willRename\":true,\"willDelete\":true,");
    p.append("\"didCreate\":true,\"didRename\":true,\"didDelete\":true},");
    p.append("\"didChangeWatchedFiles\":{\"dynamicRegistration\":true}},");
    p.append("\"textDocument\":{\"synchronization\":{\"didSave\":true},");
    p.append("\"completion\":{\"completionItem\":{\"snippetSupport\":");
    json::format_bool(p, snippets_enabled);
    p.append(",\"insertReplaceSupport\":true,");
    p.append("\"documentationFormat\":[\"markdown\",\"plaintext\"],");
    p.append("\"resolveSupport\":{\"properties\":[\"documentation\",\"detail\",\"additionalTextEdits\"]}}},");
    p.append("\"hover\":{\"contentFormat\":[\"markdown\",\"plaintext\"]},");
    p.append("\"signatureHelp\":{\"contextSupport\":true,\"signatureInformation\":{\"documentationFormat\":[\"markdown\",\"plaintext\"],");
    p.append("\"parameterInformation\":{\"labelOffsetSupport\":true},\"activeParameterSupport\":true}},");
    p.append("\"definition\":{\"linkSupport\":true},\"declaration\":{\"linkSupport\":true},");
    p.append("\"implementation\":{\"linkSupport\":true},\"typeDefinition\":{\"linkSupport\":true},");
    p.append("\"documentSymbol\":{\"hierarchicalDocumentSymbolSupport\":true},");
    p.append("\"rename\":{\"prepareSupport\":true,\"prepareSupportDefaultBehavior\":1},");
    p.append("\"codeAction\":{\"codeActionLiteralSupport\":{\"codeActionKind\":{\"valueSet\":[\"\",\"quickfix\",\"refactor\",\"source\"]}},");
    p.append("\"resolveSupport\":{\"properties\":[\"edit\",\"command\"]}},");
    p.append("\"publishDiagnostics\":{\"versionSupport\":true,\"tagSupport\":{\"valueSet\":[1,2]}},");
    p.append("\"documentLink\":{\"tooltipSupport\":true},");
    p.append("\"diagnostic\":{\"relatedDocumentSupport\":true},\"inlayHint\":{},\"colorProvider\":{}}}}");
    return rpc::request(wire, req::Initialize, p) > 0;
}

fn start(client: Client&, wire: rpc::Transport&, plan: const ServerConfig&, cwd: const u8[:],
         named_root: bool = true) -> bool {
    if plan.program.len == 0 { return false; }
    if plan.environment.len == 0 {
        if !rpc::start(wire, plan.program, plan.arguments, cwd) { return false; }
    } else {
        // Process arguments remain NUL-separated. Values are passed directly
        // through env(1), so shell interpolation is never involved.
        // Resolve against the editor's PATH before applying server-specific
        // environment variables, as helix-stdx::env::which does.
        var executable: u8[>..] = [];
        if !proc::which(plan.program, executable) { return false; }
        var args: u8[>..] = [];
        args.append("--\x00");
        args.append(plan.environment);
        args.append(executable);
        args.push(0);
        args.append(plan.arguments);
        if !rpc::start(wire, "/usr/bin/env", args, cwd) { return false; }
    }
    reset(client);
    client.id++;
    client.program.append(plan.program);
    client.arguments.append(plan.arguments);
    client.environment.append(plan.environment);
    client.name.append(plan.name);
    client.cwd.append(cwd);
    if named_root { encode_uri(cwd, client.folder); }
    client.settings.append(plan.settings);
    client.only.append(plan.only);
    client.excluded.append(plan.excluded);
    wire.timeout_ms = plan.timeout * 1000;
    return initialize(client, wire) && rpc::flush(wire);
}

fn initialized(client: Client&, wire: rpc::Transport&, result: json::Node?) -> bool {
    let caps .= json::member(result, "capabilities");
    if !rpc::object(caps) { return false; }
    rpc::value(client.capabilities, caps);
    let folders .= json::member(json::member(caps, "workspace"), "workspaceFolders");
    client.multiple_folders = rpc::boolean(folders, "supported");
    client.notify_folders = rpc::boolean(folders, "changeNotifications", true);
    client.encoding = offset_encoding(rpc::string(caps, "positionEncoding"));
    let sync .= json::member(caps, "textDocumentSync");
    // Older servers advertise a single sync kind, which implies didSave
    // support without text. In object form change and save opt in separately.
    let simple = rpc::number(sync, -1);
    let kind = if rpc::object(sync) { rpc::integer(sync, "change") } else { simple };
    client.sync_kind = if kind == 1 || kind == 2 { kind } else { 0 };
    client.send_save = (simple >= 0 && simple <= 2) || rpc::enabled(sync, "save");
    client.save_text = rpc::boolean(json::member(sync, "save"), "includeText");
    let completion .= json::member(caps, "completionProvider");
    client.resolve_completion = rpc::boolean(completion, "resolveProvider");
    client.resolve_action = rpc::boolean(json::member(caps, "codeActionProvider"), "resolveProvider");
    client.prepare_rename = rpc::boolean(json::member(caps, "renameProvider"), "prepareProvider");
    var trigger .= rpc::first(json::member(completion, "triggerCharacters"));
    while trigger {
        client.triggers.append(rpc::text(trigger));
        client.triggers.push(0);
        trigger .= trigger.next;
    }
    let help .= json::member(caps, "signatureHelpProvider");
    trigger .= rpc::first(json::member(help, "triggerCharacters"));
    while trigger {
        client.signature_triggers.append(rpc::text(trigger));
        client.signature_triggers.push(0);
        trigger .= trigger.next;
    }
    client.links = has_feature(client, "document-links") && rpc::enabled(caps, "documentLinkProvider");
    client.resolve_link = rpc::boolean(json::member(caps, "documentLinkProvider"), "resolveProvider");
    client.hints = has_feature(client, "inlay-hints") && rpc::enabled(caps, "inlayHintProvider");
    client.colors = has_feature(client, "document-colors") && rpc::enabled(caps, "colorProvider");
    client.highlights = has_feature(client, "document-highlight") && rpc::enabled(caps, "documentHighlightProvider");
    client.diagnostic = has_feature(client, "pull-diagnostics") && rpc::enabled(caps, "diagnosticProvider");
    let provider .= json::member(caps, "diagnosticProvider");
    client.identifier.append(rpc::string(provider, "identifier"));
    client.inter_file = rpc::boolean(provider, "interFileDependencies");
    client.initialized = true;
    if !rpc::notification(wire, notify::Initialized, "{}") { return false; }
    if client.settings.len > 0 && client.settings != "null" {
        var settings: u8[>..] = [];
        format(settings, "{\"settings\":", client.settings, "}");
        if !rpc::notification(wire, notify::DidChangeConfiguration, settings) { return false; }
    }
    true
}

fn feature(method: const u8[:]) -> const u8[:] {
    if method == req::Formatting || method == req::RangeFormatting { return "format"; }
    if method == req::GotoDefinition { return "goto-definition"; }
    if method == req::GotoDeclaration { return "goto-declaration"; }
    if method == req::GotoTypeDefinition { return "goto-type-definition"; }
    if method == req::GotoImplementation { return "goto-implementation"; }
    if method == req::References { return "goto-reference"; }
    if method == req::DocumentHighlightRequest { return "document-highlight"; }
    if method == req::HoverRequest { return "hover"; }
    if method == req::SignatureHelpRequest { return "signature-help"; }
    if method == req::Completion { return "completion"; }
    if method == req::DocumentSymbolRequest { return "document-symbols"; }
    if method == req::WorkspaceSymbolRequest { return "workspace-symbols"; }
    if method == req::CodeActionRequest { return "code-action"; }
    if method == req::Rename || method == req::PrepareRenameRequest { return "rename-symbol"; }
    if method == req::ExecuteCommand { return "workspace-command"; }
    if method == req::CallHierarchyPrepare { return "call-hierarchy"; }
    if method == req::DocumentLinkRequest { return "document-links"; }
    if method == req::InlayHintRequest { return "inlay-hints"; }
    if method == req::DocumentDiagnosticRequest { return "pull-diagnostics"; }
    if method == req::DocumentColor { return "document-colors"; }
    if method == notify::PublishDiagnostics { return "diagnostics"; }
    ""
}

fn has_feature(client: const Client&, feature: const u8[:]) -> bool {
    if feature.len == 0 { return true; }
    for name in split(client.excluded, '\x00') { if name == feature { return false; } }
    if client.only.len == 0 { return true; }
    for name in split(client.only, '\x00') { if name == feature { return true; } }
    false
}

fn supports(client: const Client&, method: const u8[:]) -> bool {
    client.focused && supports_document(client, method)
}

fn supports_document(client: const Client&, method: const u8[:]) -> bool {
    if !client.initialized || !has_feature(client, feature(method)) { return false; }
    var key: const u8[:] = "";
    if method == req::Formatting { key = "documentFormattingProvider"; }
    else if method == req::RangeFormatting { key = "documentRangeFormattingProvider"; }
    else if method == req::GotoDefinition { key = "definitionProvider"; }
    else if method == req::GotoDeclaration { key = "declarationProvider"; }
    else if method == req::GotoTypeDefinition { key = "typeDefinitionProvider"; }
    else if method == req::GotoImplementation { key = "implementationProvider"; }
    else if method == req::References { key = "referencesProvider"; }
    else if method == req::DocumentHighlightRequest { return client.highlights; }
    else if method == req::HoverRequest { key = "hoverProvider"; }
    else if method == req::SignatureHelpRequest { key = "signatureHelpProvider"; }
    else if method == req::Completion { key = "completionProvider"; }
    else if method == req::DocumentSymbolRequest { key = "documentSymbolProvider"; }
    else if method == req::WorkspaceSymbolRequest { key = "workspaceSymbolProvider"; }
    else if method == req::CodeActionRequest { key = "codeActionProvider"; }
    else if method == req::Rename { key = "renameProvider"; }
    else if method == req::PrepareRenameRequest { return client.prepare_rename; }
    else if method == req::ExecuteCommand { key = "executeCommandProvider"; }
    else if method == req::CallHierarchyPrepare { key = "callHierarchyProvider"; }
    else if method == req::DocumentLinkRequest { key = "documentLinkProvider"; }
    else if method == req::InlayHintRequest { return client.hints; }
    else if method == req::DocumentDiagnosticRequest { return client.diagnostic; }
    else if method == req::DocumentColor { return client.colors; }
    else { return true; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let caps, _ = json::parse(client.capabilities, parsed, decoded);
    return rpc::enabled(caps, key);
}

fn text_document(out: u8[>..]&, uri: const u8[:], version: i64 = -1) {
    out.append("{\"textDocument\":{\"uri\":");
    json::format_string(out, uri);
    if version >= 0 { format(out, ",\"version\":", version); }
}

fn notify_open(client: const Client&, wire: rpc::Transport&, uri: const u8[:], language: const u8[:],
               text: const u8[:], version: i64) -> bool {
    if !client.initialized || uri.len == 0 { return false; }
    var p: u8[>..] = [];
    text_document(p, uri, version);
    p.append(",\"languageId\":");
    json::format_string(p, language);
    p.append(",\"text\":");
    json::format_string(p, text);
    p.append("}}");
    return rpc::notification(wire, notify::DidOpenTextDocument, p);
}

fn attach(client: Client&, uri: const u8[:], text: const u8[:], version: i64) {
    client.uri.append(uri);
    client.version = version;
    if client.sync_kind == 2 { client.previous.append(text); }
}

fn did_open(client: Client&, wire: rpc::Transport&, uri: const u8[:], language: const u8[:],
            text: const u8[:], version: i64) -> bool {
    if !notify_open(client, wire, uri, language, text, version) { return false; }
    attach(client, uri, text, version);
    true
}

fn between_crlf(text: const u8[:], pos: i64) -> bool {
    pos > 0 && pos < text.len && text[pos - 1] == '\r' && text[pos] == '\n'
}

fn incremental_change(out: u8[>..]&, old: const u8[:], text: const u8[:], encoding: OffsetEncoding) {
    let prefix, suffix = diff::equal_edges(old, text);
    // Expand a shared edge if it splits a CRLF. LSP has no position between
    // the two bytes of a single line ending.
    let a = prefix - (if between_crlf(old, prefix) || between_crlf(text, prefix) { 1 } else { 0 });
    let b = suffix - (if between_crlf(old, old.len - suffix) || between_crlf(text, text.len - suffix) { 1 } else { 0 });
    let start = advance_position(Position {}, old[..a], encoding);
    let end = advance_position(start, old[a..old.len - b], encoding);
    out.append("\"range\":");
    write_range(out, Range { start, end });
    out.append(",\"text\":");
    json::format_string(out, text[a..text.len - b]);
}

fn notify_change(client: const Client&, wire: rpc::Transport&, uri: const u8[:],
                 previous: const u8[:], text: const u8[:], version: i64, coalesce: bool) -> bool {
    if client.sync_kind == 0 { return true; }
    var p: u8[>..] = [];
    text_document(p, uri, version);
    p.append("},\"contentChanges\":[{");
    if client.sync_kind == 2 {
        incremental_change(p, previous, text, client.encoding);
    } else {
        p.append("\"text\":");
        json::format_string(p, text);
    }
    p.append("}]}");
    return rpc::notification(wire, notify::DidChangeTextDocument, p, coalesce && client.sync_kind == 1);
}

fn did_change(client: Client&, wire: rpc::Transport&, text: const u8[:], version: i64) -> bool {
    event::dismiss(client.changed);
    if client.uri.len == 0 || version <= client.version { return false; }
    if !notify_change(client, wire, client.uri, client.previous, text, version, true) { return false; }
    client.version = version;
    if client.sync_kind == 2 {
        client.previous.clear();
        client.previous.append(text);
    }
    true
}

fn notify_save(client: const Client&, wire: rpc::Transport&, uri: const u8[:], text: const u8[:]) -> bool {
    if !client.initialized || !client.send_save || uri.len == 0 { return false; }
    var p: u8[>..] = [];
    text_document(p, uri);
    p.push('}');
    if client.save_text {
        p.append(",\"text\":");
        json::format_string(p, text);
    }
    p.push('}');
    rpc::notification(wire, notify::DidSaveTextDocument, p)
}

fn did_save(client: Client&, wire: rpc::Transport&, text: const u8[:]) -> bool {
    notify_save(client, wire, client.uri, text)
}

fn notify_close(wire: rpc::Transport&, uri: const u8[:]) {
    if uri.len == 0 { return; }
    var p: u8[>..] = [];
    text_document(p, uri);
    p.append("}}");
    let _ = rpc::notification(wire, notify::DidCloseTextDocument, p);
}

fn detach(client: Client&) {
    client.uri.clear();
    client.previous.clear();
    client.version = -1;
    event::dismiss(client.changed);
}

fn did_close(client: Client&, wire: rpc::Transport&) {
    notify_close(wire, client.uri);
    detach(client);
}

fn shutdown_response(body: const u8[:], request: i64) -> bool {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let message, err = json::parse(body, parsed, decoded);
    if err.len > 0 || rpc::integer(message, "id", -1) != request { return false; }
    let kind = rpc::classify(message);
    kind == rpc::Kind.Success || kind == rpc::Kind.Failure
}

fn shutdown(client: Client&, wire: rpc::Transport&) {
    if wire.handle > 0 && !wire.failed && !wire.eof {
        did_close(client, wire);
        let id = rpc::request(wire, req::Shutdown, "");
        // LSP orders Exit after the Shutdown response. Bound both waits
        // together so a stalled process cannot hold the editor open.
        let until = rpc::now() + 80;
        var body: u8[>..] = [];
        while rpc::now() < until - 20 && !wire.failed && !wire.eof {
            let _ = rpc::flush(wire);
            if rpc::receive(wire, body) {
                if shutdown_response(body, id) { break; }
            } else if !wire.eof { sleep_ms(1); }
        }
        let _ = rpc::notification(wire, notify::Exit, "");
        let _ = rpc::flush(wire);
        while rpc::now() < until && !wire.failed && !wire.eof {
            if rpc::queued(wire) { let _ = rpc::flush(wire); }
            if !rpc::receive(wire, body) && !wire.eof { sleep_ms(1); }
        }
    }
    rpc::disconnect(wire);
    reset(client);
}

fn config_value(settings: json::Node?, section: const u8[:]) -> json::Node? {
    if section.len == 0 { return settings; }
    var group: json::Node? = settings;
    for name in split(section, '.') { group .= json::member(group, name); }
    return group;
}

// helix-lsp/src/client.rs::get_merged_formatting_options. Deserialize
// the entire format map as FormattingProperty values before merging it.
// Flattened keys matching tabSize and insertSpaces override those defaults.
fn formatting_properties(settings: json::Node?) -> json::Node? {
    let properties .= json::member(settings, "format");
    if !rpc::object(properties) { return null; }
    var item .= rpc::first(properties);
    while item {
        match item.val {
            Int i => { if i.v < -2147483648 || i.v > 2147483647 { return null; } },
            Bool => {},
            Str => {},
            _ => { return null; },
        }
        item .= item.next;
    }
    properties
}

fn formatting_options(client: const Client&, tab_width: i64, spaces: bool, out: u8[>..]&) {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let settings, _ = json::parse(client.settings, parsed, decoded);
    let properties .= formatting_properties(settings);
    out.push('{');
    var item .= rpc::first(properties);
    var first = true;
    while item {
        if !first { out.push(','); }
        json::format_key(out, item.key);
        rpc::value(out, item);
        first = false;
        item .= item.next;
    }
    if json::member(properties, "tabSize") == null {
        if !first { out.push(','); }
        format(out, "\"tabSize\":", tab_width);
        first = false;
    }
    if json::member(properties, "insertSpaces") == null {
        if !first { out.push(','); }
        out.append("\"insertSpaces\":");
        json::format_bool(out, spaces);
    }
    out.push('}');
}

fn configuration(client: const Client&, params: json::Node?, out: u8[>..]&) {
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let settings, _ = json::parse(client.settings, parsed, decoded);
    out.push('[');
    var item .= rpc::first(json::member(params, "items"));
    var first = true;
    while item {
        if !first { out.push(','); }
        first = false;
        rpc::value(out, config_value(settings, rpc::string(item, "section")));
        item .= item.next;
    }
    out.push(']');
}
