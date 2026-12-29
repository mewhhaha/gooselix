// helix-lsp/src/lib.rs registry. Each process owns separate I/O stacks.
// Keep the language's configured order when choosing a feature provider.
namespace svc;

import lsp.client;
import lsp.file_event;
import lsp.documents;
import lsp_types.progress;
import lsp_types.document_diagnostic;

struct Connection {
    client: lsp::Client&,
    wire: rpc::Transport&,
    files: lsp::Watchers&,
}

var server1 = lsp::Client {};
var server2 = lsp::Client {};
var server3 = lsp::Client {};
var server4 = lsp::Client {};
var server5 = lsp::Client {};
var transport1 = rpc::Transport {};
var transport2 = rpc::Transport {};
var transport3 = rpc::Transport {};
var transport4 = rpc::Transport {};
var transport5 = rpc::Transport {};
var files1 = lsp::Watchers {};
var files2 = lsp::Watchers {};
var files3 = lsp::Watchers {};
var files4 = lsp::Watchers {};
var files5 = lsp::Watchers {};

var connections = [
    Connection { server1, transport1, files1 },
    Connection { server2, transport2, files2 },
    Connection { server3, transport3, files3 },
    Connection { server4, transport4, files4 },
    Connection { server5, transport5, files5 },
];

var next_server = 1;
var lsp_enabled = true;
var inlay_hints = false;
var diagnostics = diagnostic::Diagnostics {};
var progress: rpc::Progress[>..] = [];

struct Override { a: i64, program: i64, args: i64, b: i64 }
var overrides: Override[>..] = [];
var override_bytes: u8[>..] = [];

fn language_server(language: const u8[:], program: const u8[:], arguments: const u8[:]) {
    let a = override_bytes.len;
    override_bytes.append(language);
    let command = override_bytes.len;
    override_bytes.append(program);
    let args = override_bytes.len;
    override_bytes.append(arguments);
    overrides.push(Override { a, command, args, override_bytes.len });
}

fn diagnostic_at(cursor: i64) -> const u8[:] {
    let i = diagnostic::at(diagnostics, buffer.path, cursor);
    if i < 0 { return ""; }
    diagnostic::field(diagnostics, diagnostics.entries[i].message)
}

fn current_document(c: Connection) -> lsp::Document {
    return lsp::Document { buffer.text, buffer.starts, c.client.encoding };
}

fn start_connection(c: Connection, plan: const lsp::ServerConfig&, dir: const u8[:]) -> bool {
    if !lsp::start(c.client, c.wire, plan, dir) { return false; }
    c.client.id = next_server;
    next_server++;
    true
}

var activity_clock: i64 = 0;

fn matches_server(only: const u8[:], name: const u8[:]) -> bool {
    if only.len == 0 { return true; }
    for entry in split(only, ' ') { if entry == name { return true; } }
    false
}

fn unknown_servers(arg: const u8[:], restart: bool) -> bool {
    if arg.len == 0 { return false; }
    var user: u8[>..] = [];
    var names: u8[>..] = [];
    if restart {
        lsp::language_config(buffer.cwd, buffer.path, trusted, user);
        lsp::server_names(user, buffer.language, names);
    }
    var missing: u8[>..] = [];
    var count = 0;
    for name in split(arg, ' ') {
        if name.len == 0 { continue; }
        var found = false;
        for c in connections {
            if c.client.focused && c.wire.handle > 0 && c.client.name == name { found = true; break; }
        }
        if !found {
            for entry in split(names, '\x00') { if entry == name { found = true; break; } }
        }
        if found { continue; }
        if count > 0 { missing.append(", "); }
        count++;
        missing.append(name);
    }
    if count == 0 { return false; }
    var message: u8[>..] = [];
    format(message, if count > 1 { "Unknown language servers: " } else { "Unknown language server: " }, missing);
    status(message, event::Severity.Error);
    true
}

fn close_connection(c: Connection) {
    if c.client.initialized && !c.wire.failed && !c.wire.eof {
        for doc, i in documents {
            if i != foreground && associated(doc, c.client.id) {
                lsp::notify_close(c.wire, stored(doc.uri));
            }
        }
    }
    forget_provider(c.client.id);
    lsp::shutdown(c.client, c.wire);
    c.files.watchers.clear();
    c.files.bytes.clear();
}

fn stop_servers() {
    for c in connections { close_connection(c); }
    diagnostic::clear(diagnostics);
    progress.clear();
    event::request_redraw(redraw);
}

fn open_document(c: Connection) {
    if foreground < 0 || !c.client.focused { return; }
    let id = stored(documents[foreground].language_id);
    let _ = lsp::did_open(c.client, c.wire, buffer.uri, id, buffer.text, buffer.version);
}

fn open_hidden(c: Connection, doc: OpenDocument) {
    let _ = lsp::notify_open(c.client, c.wire, stored(doc.uri), stored(doc.language_id), stored(doc.text), doc.version);
}

// Startup may complete after several buffer switches. The server sees the
// latest revision of each associated document exactly once at initialization.
fn open_associated(c: Connection) {
    for doc, i in documents {
        if i != foreground && associated(doc, c.client.id) { open_hidden(c, doc); }
    }
    if c.client.focused {
        open_document(c);
        event::schedule(c.client.refresh, rpc::now(), 25);
    }
}

fn send_changes(c: Connection) {
    if c.client.focused && c.client.initialized && c.client.uri == buffer.uri && c.client.version != buffer.version {
        let _ = lsp::did_change(c.client, c.wire, buffer.text, buffer.version);
    }
}

fn suspend_current() {
    if foreground >= 0 {
        release_bytes(documents[foreground].text);
        documents[foreground].text = retain_bytes(buffer.text);
        documents[foreground].version = buffer.version;
    }
    for c in connections {
        if c.wire.handle <= 0 || !c.client.focused { continue; }
        send_changes(c);
        // Full sync coalescing only applies to the same document. Unlike a
        // close, a focus change doesn't itself enqueue a barrier message.
        if rpc::queued(c.wire) { c.wire.packets[c.wire.packets.len - 1].snapshot = false; }
        lsp::detach(c.client);
        c.client.focused = false;
    }
    foreground = -1;
}

fn closed(file: const u8[:]) {
    let index = document_index(file);
    if index < 0 { return; }
    let doc = documents[index];
    for c in connections {
        if !associated(doc, c.client.id) { continue; }
        if c.client.initialized { lsp::notify_close(c.wire, stored(doc.uri)); }
        if index == foreground { lsp::detach(c.client); c.client.focused = false; }
    }
    release_document(index);
}

fn matches_plan(c: Connection, plan: const lsp::ServerConfig&, dir: const u8[:]) -> bool {
    c.wire.handle > 0 && c.client.name == plan.name && c.client.cwd == dir &&
    c.client.program == plan.program && c.client.arguments == plan.arguments &&
    c.client.environment == plan.environment && c.client.settings == plan.settings &&
    c.client.only == plan.only && c.client.excluded == plan.excluded
}

fn bind_provider(index: i64, plan: const lsp::ServerConfig&, dir: const u8[:], spawn: bool) {
    if plan.program.len == 0 { return; }
    var slot = -1;
    var free = -1;
    var oldest = -1;
    for c, i in connections {
        if matches_plan(c, plan, dir) { slot = i; break; }
        if c.wire.handle <= 0 && free < 0 { free = i; }
        if c.wire.handle > 0 && !c.client.focused &&
           (oldest < 0 || c.client.last_used < connections[oldest].client.last_used) { oldest = i; }
    }
    if slot < 0 {
        if !spawn { return; }
        slot = free;
        if slot < 0 {
            // Reserve focused providers. Opening a hidden buffer must never
            // evict a running language server needed by the active document.
            if index != foreground || oldest < 0 { return; }
            slot = oldest;
            close_connection(connections[slot]);
        }
        if !start_connection(connections[slot], plan, dir) { return; }
        connections[slot].client.focused = index == foreground;
    }
    let c = connections[slot];
    let doc = documents[index];
    let linked = associated(doc, c.client.id);
    associate(index, c.client.id);
    if index == foreground {
        activity_clock++;
        c.client.last_used = activity_clock;
        c.client.focused = true;
        if c.client.initialized && c.client.uri.len == 0 {
            if linked {
                lsp::attach(c.client, stored(doc.uri), stored(doc.text), doc.version);
                send_changes(c);
            } else { open_document(c); }
        }
    } else if c.client.initialized && !linked { open_hidden(c, doc); }
}

fn bind_document(index: i64, user: const u8[:], only: const u8[:], spawn: bool) {
    if !lsp_enabled || index < 0 { return; }
    let doc = documents[index];
    var lang: u8[>..] = [];
    lang.append(stored(doc.language));
    var dir: u8[>..] = [];
    lsp::workspace(user, lang, stored(doc.file), stored(doc.cwd), dir);
    // Session-local overrides outrank user config and the default registry.
    for j in overrides.len {
        let o = overrides[overrides.len - j - 1];
        if override_bytes[o.a..o.program] != lang { continue; }
        if !matches_server(only, lang) { return; }
        var plan = lsp::ServerConfig {};
        plan.name.append(lang);
        plan.program.append(override_bytes[o.program..o.args]);
        plan.arguments.append(override_bytes[o.args..o.b]);
        bind_provider(index, plan, dir, spawn);
        return;
    }
    var override: u8[>..] = [];
    if env("GOOSELIX_LSP", override) {
        if override.len > 0 && matches_server(only, lang) {
            var plan = lsp::ServerConfig {};
            plan.name.append(lang);
            plan.program.append(override);
            bind_provider(index, plan, dir, spawn);
        }
        return;
    }
    var names: u8[>..] = [];
    lsp::server_names(user, lang, names);
    for name in split(names, '\x00') {
        if name.len == 0 || !matches_server(only, name) { continue; }
        var plan = lsp::ServerConfig {};
        lsp::configure(user, name, plan);
        lsp::language_features(user, lang, plan);
        bind_provider(index, plan, dir, spawn);
    }
}

fn start_servers(only: const u8[:] = "") {
    if foreground < 0 || !lsp_enabled { return; }
    var user: u8[>..] = [];
    lsp::language_config(buffer.cwd, buffer.path, trusted, user);
    bind_document(foreground, user, only, true);
    // Re-associate already open buffers after restarting a server. Limit this
    // pass to existing connections so hidden files never displace active ones.
    for doc, i in documents {
        if i == foreground || doc.version < 0 { continue; }
        user.clear();
        lsp::language_config(stored(doc.cwd), stored(doc.file), trusted, user);
        bind_document(i, user, only, false);
    }
}

fn cancel_stale(c: Connection) {
    var i = 0;
    while i < c.wire.pending.len {
        let pending = c.wire.pending[i];
        if pending.version >= 0 && pending.version != buffer.version {
            let _ = rpc::cancel(c.wire, pending.id);
        } else { i++; }
    }
}

fn file_event(file: const u8[:], kind: i64) {
    var path: u8[>..] = [];
    path.append(file);
    for c in connections {
        if c.client.initialized { lsp::file_event(c.wire, c.files, path, kind); }
    }
}
