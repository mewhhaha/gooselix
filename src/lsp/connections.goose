// helix-lsp/src/lib.rs registry. Each process owns separate I/O stacks.
// Keep the language's configured order when choosing a feature provider.
namespace svc;

import lsp.client;
import lsp.file_event;
import lsp.state;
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

var server_language: u8[>..] = [];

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
            if c.wire.handle > 0 && c.client.name == name { found = true; break; }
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

fn start_servers(only: const u8[:] = "") {
    if buffer.path.len == 0 || !lsp_enabled { return; }
    var user: u8[>..] = [];
    lsp::language_config(buffer.cwd, buffer.path, trusted, user);
    server_language.clear();
    if !toml::decode(lsp::language_option(user, buffer.language, "language-id"), server_language) {
        server_language.append(lsp::language(buffer.language).id);
    }
    var dir: u8[>..] = [];
    lsp::workspace(user, buffer.language, buffer.path, buffer.cwd, dir);
    // Session-local overrides outrank user config and the default registry.
    for j in overrides.len {
        let o = overrides[overrides.len - j - 1];
        if override_bytes[o.a..o.program] != buffer.language { continue; }
        var plan = lsp::ServerConfig {};
        plan.name.append(buffer.language);
        plan.program.append(override_bytes[o.program..o.args]);
        plan.arguments.append(override_bytes[o.args..o.b]);
        let _ = start_connection(connections[0], plan, dir);
        return;
    }
    var override: u8[>..] = [];
    if env("GOOSELIX_LSP", override) {
        if override.len > 0 {
            var plan = lsp::ServerConfig {};
            plan.name.append(buffer.language);
            plan.program.append(override);
            let _ = start_connection(connections[0], plan, dir);
        }
        return;
    }
    var names: u8[>..] = [];
    lsp::server_names(user, buffer.language, names);
    var next = 0;
    for name in split(names, '\x00') {
        if name.len == 0 || !matches_server(only, name) { continue; }
        while next < connections.len && connections[next].wire.handle > 0 { next++; }
        if next == connections.len { break; }
        var plan = lsp::ServerConfig {};
        lsp::configure(user, name, plan);
        lsp::language_features(user, buffer.language, plan);
        if start_connection(connections[next], plan, dir) {
            next++;
            if next == connections.len { break; }
        }
    }
}

fn stop_servers() {
    for c in connections {
        lsp::shutdown(c.client, c.wire);
        c.files.watchers.clear();
        c.files.bytes.clear();
    }
    diagnostic::clear(diagnostics);
    progress.clear();
    event::request_redraw(redraw);
}

fn open_document(c: Connection) {
    let id = if server_language.len > 0 { server_language[..] } else { lsp::language(buffer.language).id };
    let _ = lsp::did_open(c.client, c.wire, buffer.uri, id, buffer.text, buffer.version);
}

fn send_changes(c: Connection) {
    if c.client.initialized && c.client.uri == buffer.uri && c.client.version != buffer.version {
        let _ = lsp::did_change(c.client, c.wire, buffer.text, buffer.version);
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
