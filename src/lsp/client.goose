// helix-lsp/src/client.rs. All outbound messages share one ordered transport.
namespace lsp;

import version;
import lsp.config;
import stdx.string_list;
import lsp.transport;
import lsp_types.client_capabilities;
import event.debounce;
import platform.linux;
import stdx.pool;

namespace req = lsp_request;
namespace notify = lsp_notification;

var snippets_enabled = true;
var snapshot_pool = slice_pool<u8> {};

// LanguageServerFeature in helix-core/src/syntax/config.rs. Each language
// filters the features of a server by itself, and they all share the process.
let FEATURES: const u8[:][21] = [
    "format", "goto-declaration", "goto-definition", "goto-type-definition", "goto-reference",
    "goto-implementation", "signature-help", "hover", "document-highlight", "completion", "code-action",
    "document-links", "workspace-command", "document-symbols", "workspace-symbols", "diagnostics",
    "pull-diagnostics", "rename-symbol", "inlay-hints", "document-colors", "call-hierarchy",
];
const ALL_FEATURES: i64 = -1;

// Names are separated by NUL, without one at the end.
fn feature_bits(names: const u8[:]) -> i64 {
    var bits = 0;
    for name in split(names, '\0') {
        for feature, i in FEATURES { if name == feature { bits |= 1 << i; } }
    }
    bits
}

fn plan_features(plan: const ServerConfig&) -> i64 {
    (if plan.only.len == 0 { ALL_FEATURES } else { feature_bits(plan.only) }) & ~feature_bits(plan.excluded)
}

struct Client {
    id: i64 = 0, focused: bool = true, priority: i64 = 0,
    name: svc_pool::Span = svc_pool::Span {}, cwd: svc_pool::Span = svc_pool::Span {}, folder: svc_pool::Span = svc_pool::Span {},
    additional_folders: svc_pool::Span = svc_pool::Span {}, multiple_folders: bool = false, notify_folders: bool = false,
    settings: svc_pool::Span = svc_pool::Span {}, project: svc_pool::Span = svc_pool::Span {},
    features: i64 = ALL_FEATURES, // as the language of the focused document filters them
    capabilities: svc_pool::Span = svc_pool::Span {},
    initialized: bool = false,
    // As in Helix, a server whose initialization failed stays connected
    // and unused until it exits or the user stops it.
    uri: svc_pool::Span = svc_pool::Span {}, previous: svc_pool::Span = svc_pool::Span {}, version: i64 = -1,
    previous_end: Position = Position {}, previous_missing: bool = false,
    encoding: OffsetEncoding = OffsetEncoding.Utf16,
    sync_kind: i64 = 1, send_save: bool = true, save_text: bool = false,
    resolve_completion: bool = false,
    resolve_action: bool = false,
    prepare_rename: bool = false,
    links: bool = false, resolve_link: bool = false,
    triggers: svc_pool::Span = svc_pool::Span {}, signature_triggers: svc_pool::Span = svc_pool::Span {},
    identifier: svc_pool::Span = svc_pool::Span {},
    hints: bool = false, colors: bool = false, highlights: bool = false, signature_provider: bool = false,
    diagnostic: bool = false, inter_file: bool = false,
    next_pull: event::Debounce = event::Debounce {},
    next_details: event::Debounce = event::Debounce {},
    all_pulls: event::Debounce = event::Debounce {},
    changed: event::Debounce = event::Debounce {},
}

fn reset(client: Client&) {
    client.focused = true;
    svc_pool::clear(client.project);
    svc_pool::clear(client.name);
    svc_pool::clear(client.cwd);
    svc_pool::clear(client.folder);
    svc_pool::clear(client.additional_folders);
    client.multiple_folders = false;
    client.notify_folders = false;
    svc_pool::clear(client.settings);
    client.features = ALL_FEATURES;
    svc_pool::clear(client.capabilities);
    client.initialized = false;
    svc_pool::clear(client.uri);
    svc_pool::release(snapshot_pool, client.previous);
    client.previous_missing = false;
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
    svc_pool::clear(client.triggers);
    svc_pool::clear(client.signature_triggers);
    svc_pool::clear(client.identifier);
    client.hints = false;
    client.colors = false;
    client.highlights = false;
    client.signature_provider = false;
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
        workspace_entry(svc_pool::bytes(client.folder), out);
        first = false;
    }
    for uri in split(svc_pool::bytes(client.additional_folders), '\x00') {
        if uri.len == 0 { continue; }
        if !first { out.push(','); }
        workspace_entry(uri, out);
        first = false;
    }
    out.push(']');
}

fn add_workspace(client: Client&, wire: rpc::Transport&, directory: const u8[:], named: bool) -> bool {
    let primary = directory == svc_pool::bytes(client.cwd);
    if primary && (!client.multiple_folders || client.folder.len > 0) { return true; }
    if !client.multiple_folders { return false; }
    if !named { return true; }
    var folder: u8[>..] = [];
    encode_uri(directory, folder);
    if folder.len == 0 { return false; }
    for uri in split(svc_pool::bytes(client.additional_folders), '\x00') { if uri == folder { return true; } }
    if client.notify_folders {
        var params: u8[>..] = [];
        params.append("{\"event\":{\"added\":[");
        workspace_entry(folder, params);
        params.append("],\"removed\":[]}}");
        if !rpc::notification(wire, notify::DidChangeWorkspaceFolders, params) { return false; }
    }
    if primary { svc_pool::add(client.folder, folder); }
    else { svc_pool::add(client.additional_folders, folder); svc_pool::byte(client.additional_folders, 0); }
    true
}

// On trust revocation a multi-root process may still serve another open
// workspace. Remove only the affected root, including the initial folder.
fn remove_workspace(client: Client&, wire: rpc::Transport&, directory: const u8[:]) {
    if !client.multiple_folders || directory.len == 0 { return; }
    var folder: u8[>..] = [];
    encode_uri(directory, folder);
    if svc_pool::bytes(client.folder) == folder { svc_pool::clear(client.folder); }
    else {
        var retained: u8[>..] = [];
        for uri in split(svc_pool::bytes(client.additional_folders), '\x00') {
            if uri.len == 0 || uri == folder { continue; }
            retained.append(uri);
            retained.push(0);
        }
        if retained.len == client.additional_folders.len { return; }
        svc_pool::clear(client.additional_folders);
        svc_pool::add(client.additional_folders, retained);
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
    format(p, "{\"processId\":", unix::hx_pid(), ",\"clientInfo\":{\"name\":\"gooselix\",\"version\":\"",
           version::NUMBER, "\"},\"rootUri\":");
    if client.folder.len > 0 { json::format_string(p, svc_pool::bytes(client.folder)); }
    else { p.append("null"); }
    p.append(",\"rootPath\":");
    json::format_string(p, svc_pool::bytes(client.cwd));
    p.append(",\"workspaceFolders\":");
    workspace_folders(client, p);
    let settings = svc_pool::bytes(client.settings);
    if settings.len > 0 && settings != "null" { p.append(",\"initializationOptions\":"); p.append(settings); }
    p.append(",\"capabilities\":");
    client_capabilities(p, snippets_enabled);
    p.push('}');
    return rpc::request(wire, req::Initialize, p) > 0;
}

fn start(client: Client&, wire: rpc::Transport&, plan: const ServerConfig&, cwd: const u8[:],
         named_root: bool = true) -> bool {
    if plan.program.len == 0 || !string_list::usable(plan.arguments) || !string_list::usable(plan.environment) {
        return false;
    }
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
    svc_pool::add(client.name, plan.name);
    svc_pool::add(client.cwd, cwd);
    if named_root {
        var folder: u8[>..] = [];
        encode_uri(cwd, folder);
        svc_pool::set(client.folder, folder);
    }
    svc_pool::add(client.settings, plan.settings);
    client.features = plan_features(plan);
    wire.timeout_ms = timeout_ms(plan.timeout);
    return initialize(client, wire) && rpc::flush(wire);
}

fn initialized(client: Client&, wire: rpc::Transport&, result: json::WireNode?) -> bool {
    let caps .= json::member(result, "capabilities");
    if !rpc::object(caps) { return false; }
    var encoded: u8[>..] = [];
    rpc::value(encoded, caps);
    svc_pool::set(client.capabilities, encoded);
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
        svc_pool::add(client.triggers, rpc::text(trigger));
        svc_pool::byte(client.triggers, 0);
        trigger .= trigger.next;
    }
    client.signature_provider = rpc::enabled(caps, "signatureHelpProvider");
    let help .= json::member(caps, "signatureHelpProvider");
    trigger .= rpc::first(json::member(help, "triggerCharacters"));
    while trigger {
        svc_pool::add(client.signature_triggers, rpc::text(trigger));
        svc_pool::byte(client.signature_triggers, 0);
        trigger .= trigger.next;
    }
    client.links = rpc::enabled(caps, "documentLinkProvider");
    client.resolve_link = rpc::boolean(json::member(caps, "documentLinkProvider"), "resolveProvider");
    client.hints = rpc::enabled(caps, "inlayHintProvider");
    client.colors = rpc::enabled(caps, "colorProvider");
    client.highlights = rpc::enabled(caps, "documentHighlightProvider");
    client.diagnostic = rpc::enabled(caps, "diagnosticProvider");
    let provider .= json::member(caps, "diagnosticProvider");
    svc_pool::add(client.identifier, rpc::string(provider, "identifier"));
    client.inter_file = rpc::boolean(provider, "interFileDependencies");
    client.initialized = true;
    if !rpc::notification(wire, notify::Initialized, "{}") { return false; }
    if client.settings.len > 0 && svc_pool::bytes(client.settings) != "null" {
        var settings: u8[>..] = [];
        format(settings, "{\"settings\":", svc_pool::bytes(client.settings), "}");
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

fn has_feature(features: i64, feature: const u8[:]) -> bool {
    feature.len == 0 || (features & feature_bits(feature)) != 0
}

fn has_feature(client: const Client&, feature: const u8[:]) -> bool { has_feature(client.features, feature) }

// What a server offers the focused document, and another one.
fn supports(client: const Client&, method: const u8[:]) -> bool {
    client.focused && supports_document(client, method, client.features)
}

fn supports_document(client: const Client&, method: const u8[:], features: i64) -> bool {
    if !client.initialized || !has_feature(features, feature(method)) { return false; }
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
    else if method == req::SignatureHelpRequest { return client.signature_provider; }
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
    capability(client, key)
}

fn capability(client: const Client&, key: const u8[:]) -> bool {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let caps, _ = json::parse(svc_pool::bytes(client.capabilities), parsed, decoded);
    return rpc::enabled(caps, key);
}

fn text_document(out: u8[>..]&, uri: const u8[:], version: i64 = -1) {
    out.append("{\"textDocument\":{\"uri\":");
    json::format_string(out, uri);
    if version >= 0 { format(out, ",\"version\":", version); }
}

// A stamp is the editor's global revision of the text, which lets providers
// share one copy. Versions count the edits of a single document.
fn notify_open(client: const Client&, wire: rpc::Transport&, uri: const u8[:], language: const u8[:],
               text: const u8[:], version: i64, stamp: i64 = 0) -> bool {
    if !client.initialized || uri.len == 0 { return false; }
    var p: u8[>..] = [];
    text_document(p, uri, version);
    p.append(",\"languageId\":");
    json::format_string(p, language);
    p.append(",\"text\":");
    if text.len >= rpc::STREAM_THRESHOLD {
        return rpc::text_notification(wire, rpc::Snapshot.Open, notify::DidOpenTextDocument, p, text, stamp);
    }
    rpc::write_string(p, text);
    p.append("}}");
    return rpc::notification(wire, notify::DidOpenTextDocument, p);
}

// A tracked transaction comes from the same before/after pair used to
// encode this notification. Preserve equal spans of the previous revision
// instead of copying a large file again for every incremental provider.
fn patch_previous(client: Client&, text: const u8[:], edits: const diff::Change[:]) -> bool {
    if client.previous_missing || edits.len == 0 || client.previous.capacity == 0 ||
       (client.previous.capacity > 4096 && text.len < client.previous.capacity / 2) { return false; }
    let old_len = client.previous.len;
    if text.len > client.previous.capacity {
        // Leave a little room for typing. A large paste is cheaper to copy
        // once into a new run than to resize and then overwrite the growth.
        if text.len - old_len > 65536 { return false; }
        let limit = unix::document_limit();
        var capacity = text.len + min(4096, max(32, text.len / 8));
        if !pooled::fits(snapshot_pool, capacity, limit, client.previous.at, client.previous.capacity) {
            capacity = text.len;
            if !pooled::fits(snapshot_pool, capacity, limit, client.previous.at, client.previous.capacity) {
                return false;
            }
        }
        svc_pool::grow(snapshot_pool, client.previous, capacity);
    }
    client.previous.len = text.len;
    let dst = svc_pool::view(snapshot_pool, client.previous);
    var tail = 0;
    for h in edits {
        let start = if h.start == h.a { h.a } else { tail };
        if h.b > start { dst[start..h.b].copy_from(text[start..h.b]); }
        tail = h.b;
    }
    if old_len != text.len && tail < text.len { dst[tail..].copy_from(text[tail..]); }
    true
}

// The last valid LSP position is sufficient to replace a full revision
// when several providers cannot all retain incremental snapshots.
fn remember_snapshot(client: Client&, text: const u8[:], starts: const i64[:] = []) {
    svc_pool::release(snapshot_pool, client.previous);
    client.previous_missing = false;
    if client.sync_kind != 2 { return; }
    if !pooled::fits(snapshot_pool, text.len, unix::document_limit()) {
        client.previous_missing = true;
        client.previous_end = if starts.len > 0 {
            pos_to_lsp_pos(Document { text, starts, client.encoding }, text.len)
        } else { advance_position(Position {}, text, client.encoding) };
        return;
    }
    svc_pool::replace(snapshot_pool, client.previous, text);
}

fn attach(client: Client&, uri: const u8[:], text: const u8[:], version: i64) {
    svc_pool::add(client.uri, uri);
    client.version = version;
    remember_snapshot(client, text);
}

fn did_open(client: Client&, wire: rpc::Transport&, uri: const u8[:], language: const u8[:],
            text: const u8[:], version: i64, stamp: i64 = 0) -> bool {
    if !notify_open(client, wire, uri, language, text, version, stamp) { return false; }
    attach(client, uri, text, if stamp > 0 { stamp } else { version });
    true
}

// helix-lsp/src/client.rs::changeset_to_changes. Each range is relative to
// the document after the preceding changes, so compute the start in the
// output snapshot and extend it by the removed text from the input.
fn changeset_to_changes(out: u8[>..]&, old: const u8[:], text: const u8[:], encoding: OffsetEncoding,
                        changes: const diff::Change[:], starts: const i64[:]) -> bool {
    let limit = min(unix::document_limit(), rpc::MAX_MESSAGE_BYTES) - 512;
    var start = Position {};
    var previous = 0;
    for h, i in changes {
        if 6 * (h.b - h.a) > limit - out.len { return false; }
        if i > 0 { out.append("},{"); }
        if i == 0 && starts.len > 0 {
            start = pos_to_lsp_pos(Document { text, starts, encoding }, h.a);
        } else {
            start = advance_position(start, text[previous..h.a], encoding);
        }
        let end = advance_position(start, old[h.start..h.end], encoding);
        out.append("\"range\":");
        write_range(out, Range { start, end });
        out.append(",\"text\":");
        rpc::write_string(out, text[h.a..h.b]);
        previous = h.a;
    }
    true
}

fn single_change(old: const u8[:], text: const u8[:]) -> diff::Change {
    let prefix, suffix = diff::equal_edges(old, text);
    // Expand a shared edge if it splits a CRLF. LSP has no position between
    // the two bytes of a single line ending.
    let a = prefix - (if between_crlf(old, prefix) || between_crlf(text, prefix) { 1 } else { 0 });
    let b = suffix - (if between_crlf(old, old.len - suffix) || between_crlf(text, text.len - suffix) { 1 } else { 0 });
    diff::Change { a, old.len - b, a, text.len - b }
}

fn incremental_change(out: u8[>..]&, old: const u8[:], text: const u8[:], encoding: OffsetEncoding) -> bool {
    changeset_to_changes(out, old, text, encoding, [single_change(old, text)], [])
}

fn range_change(wire: rpc::Transport&, uri: const u8[:], span: Range, replacement: const u8[:],
                version: i64, stamp: i64) -> bool {
    var p: u8[>..] = [];
    text_document(p, uri, version);
    p.append("},\"contentChanges\":[{\"range\":");
    write_range(p, span);
    p.append(",\"text\":");
    rpc::text_notification(wire, rpc::Snapshot.Replacement, notify::DidChangeTextDocument, p, replacement, stamp)
}

fn replacement_change(wire: rpc::Transport&, uri: const u8[:], end: Position, text: const u8[:],
                      version: i64, stamp: i64 = 0) -> bool {
    range_change(wire, uri, Range { Position {}, end }, text, version, stamp)
}

fn notify_change(client: const Client&, wire: rpc::Transport&, uri: const u8[:],
                 previous: const u8[:], text: const u8[:], version: i64,
                 edits: const diff::Change[:] = [], starts: const i64[:] = [], stamp: i64 = 0) -> bool {
    if client.sync_kind == 0 { return true; }
    if client.sync_kind == 1 { return rpc::full_change(wire, uri, version, text, stamp); }
    let first = if edits.len > 0 { edits[0] } else { single_change(previous, text) };
    if edits.len <= 1 && first.b - first.a >= rpc::STREAM_THRESHOLD {
        let start = if starts.len > 0 { pos_to_lsp_pos(Document { text, starts, client.encoding }, first.a) }
                    else { advance_position(Position {}, text[..first.a], client.encoding) };
        let end = advance_position(start, previous[first.start..first.end], client.encoding);
        let whole = first.a == 0 && first.b == text.len;
        return range_change(wire, uri, Range { start, end }, text[first.a..first.b], version,
                            if whole { stamp } else { 0 });
    }
    var p: u8[>..] = [];
    text_document(p, uri, version);
    p.append("},\"contentChanges\":[{");
    let fits = if edits.len > 0 { changeset_to_changes(p, previous, text, client.encoding, edits, starts) }
               else { changeset_to_changes(p, previous, text, client.encoding, [first], starts) };
    if !fits {
        let end = advance_position(Position {}, previous, client.encoding);
        return replacement_change(wire, uri, end, text, version, stamp);
    }
    p.append("}]}");
    return rpc::notification(wire, notify::DidChangeTextDocument, p);
}

fn did_change(client: Client&, wire: rpc::Transport&, text: const u8[:], version: i64,
              edits: const diff::Change[:] = [], starts: const i64[:] = [], stamp: i64 = 0) -> bool {
    event::dismiss(client.changed);
    let revision = if stamp > 0 { stamp } else { version };
    if client.uri.len == 0 || revision <= client.version { return false; }
    let uri = svc_pool::bytes(client.uri);
    if client.previous_missing {
        if !replacement_change(wire, uri, client.previous_end, text, version, stamp) { return false; }
    } else {
        let old = svc_pool::view(snapshot_pool, client.previous);
        if !notify_change(client, wire, uri, old, text, version, edits, starts, stamp) { return false; }
    }
    client.version = revision;
    if stamp == 0 || client.sync_kind != 2 || !patch_previous(client, text, edits) {
        remember_snapshot(client, text, starts);
    }
    true
}

fn notify_save(client: const Client&, wire: rpc::Transport&, uri: const u8[:], text: const u8[:],
               retained: svc_pool::Span = svc_pool::Span {}) -> bool {
    if !client.initialized || !client.send_save || uri.len == 0 { return false; }
    var p: u8[>..] = [];
    text_document(p, uri);
    p.push('}');
    if client.save_text {
        p.append(",\"text\":");
        if text.len >= rpc::STREAM_THRESHOLD {
            return rpc::text_notification(wire, rpc::Snapshot.Save, notify::DidSaveTextDocument, p, text, 0, retained);
        }
        rpc::write_string(p, text);
    }
    p.push('}');
    rpc::notification(wire, notify::DidSaveTextDocument, p)
}

fn did_save(client: Client&, wire: rpc::Transport&, text: const u8[:]) -> bool {
    notify_save(client, wire, svc_pool::bytes(client.uri), text)
}

fn notify_close(wire: rpc::Transport&, uri: const u8[:]) {
    if uri.len == 0 { return; }
    var p: u8[>..] = [];
    text_document(p, uri);
    p.append("}}");
    let _ = rpc::notification(wire, notify::DidCloseTextDocument, p);
}

fn detach(client: Client&) {
    svc_pool::clear(client.uri);
    svc_pool::release(snapshot_pool, client.previous);
    client.previous_missing = false;
    client.version = -1;
    event::dismiss(client.changed);
}

// helix-lsp/src/client.rs::force_shutdown. Queue Shutdown and Exit in
// order. Shutdown is deliberately untracked so an unresponsive server
// cannot hold up another process or the editor's quit operation.
fn force_shutdown(client: Client&, wire: rpc::Transport&) {
    if wire.handle <= 0 || wire.failed || wire.eof || wire.sealed { return; }
    wire.seq++;
    var body: u8[>..] = [];
    rpc::message(body, req::Shutdown, "", wire.seq);
    let _ = rpc::enqueue(wire, body);
    let _ = rpc::notification(wire, notify::Exit, "");
}

fn shutdown(client: Client&, wire: rpc::Transport&) {
    force_shutdown(client, wire);
    rpc::close_many([rpc::Closing { wire: wire, .. }]);
    reset(client);
}

fn config_value(settings: json::WireNode?, section: const u8[:]) -> json::WireNode? {
    if section.len == 0 { return settings; }
    var group: json::WireNode? = settings;
    for name in split(section, '.') { group .= json::member(group, name); }
    return group;
}

// helix-lsp/src/client.rs::get_merged_formatting_options. Deserialize
// the entire format map as FormattingProperty values before merging it.
// Flattened keys matching tabSize and insertSpaces override those defaults.
fn formatting_properties(settings: json::WireNode?) -> json::WireNode? {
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
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let settings, _ = json::parse(svc_pool::bytes(client.settings), parsed, decoded);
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

fn configuration(client: const Client&, params: json::WireNode?, out: u8[>..]&) {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let settings, _ = json::parse(svc_pool::bytes(client.settings), parsed, decoded);
    out.push('[');
    var item .= rpc::first(rpc::field(params,"items",0));
    var first = true;
    while item {
        if !first { out.push(','); }
        first = false;
        rpc::value(out, config_value(settings,rpc::text(rpc::field(item,"section",1))));
        item .= item.next;
    }
    out.push(']');
}
