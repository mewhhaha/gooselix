// helix-lsp/src/lib.rs registry. Each process owns separate I/O buffers.
// Keep the language's configured order when choosing a feature provider.
namespace svc;

import loader.toml_tree;
import lsp.preferences;
import core.command_line;
import stdx.token_list;

import lsp.client;
import lsp.reports;
import lsp.file_event;
import lsp.pull;
import lsp.link_cache;
import lsp.document_colors;
import lsp.progress;
import lsp_types.document_diagnostic;

struct Connection {
    client: lsp::Client&,
    wire: rpc::Transport&,
    files: lsp::Watchers&,
}

// Connection references can be sorted independently from their storage.
// Grow-only Goose stacks keep existing record addresses valid across pushes.
struct Process {
    client: lsp::Client = lsp::Client {},
    wire: rpc::Transport = rpc::Transport {},
    files: lsp::Watchers = lsp::Watchers {},
}

var processes: Process[>..] = [];
var connections: Connection[>..] = [];

fn allocate_connection() -> i64 {
    let n = processes.len;
    processes.push(Process {});
    let process .= processes[n];
    connections.push(Connection { process.client, process.wire, process.files });
    n
}

var root_directories: u8[>..] = [];

fn workspace_roots(paths: const u8[:]) {
    root_directories.clear();
    root_directories.append(paths);
}

var next_server = 1;
struct Override { a: i64, program: i64, args: i64, b: i64 }
root struct ServerRules {
    entries: Override[>..] = [],
    bytes: u8[>..] = [],
}
var server_rules = ServerRules {};

fn language_server(language: const u8[:], program: const u8[:], arguments: const u8[:]) {
    let a = server_rules.bytes.len;
    server_rules.bytes.append(language);
    let command = server_rules.bytes.len;
    server_rules.bytes.append(program);
    let args = server_rules.bytes.len;
    server_rules.bytes.append(arguments);
    server_rules.entries.push(Override { a, command, args, server_rules.bytes.len });
}

fn diagnostic_at(cursor: i64) -> const u8[:] {
    let diagnostics .= live_diagnostics();
    let i = diagnostic::at(diagnostics, buffer.path, cursor);
    if i < 0 { return ""; }
    diagnostic::field(diagnostics, diagnostics.entries[i].message)
}

fn current_document(c: Connection) -> lsp::Document {
    return lsp::Document { snapshot_text(), snapshot_rows(), c.client.encoding };
}

fn start_connection(c: Connection, plan: const lsp::ServerConfig&, dir: const u8[:], named: bool) -> bool {
    if !lsp::start(c.client, c.wire, plan, dir, named) {
        rpc::disconnect(c.wire);
        lsp::reset(c.client);
        c.client.id = 0;
        return false;
    }
    c.client.id = next_server;
    next_server++;
    true
}

fn matches_server(only: const u8[:], name: const u8[:]) -> bool {
    // An empty filter applies to every server. A single terminator
    // selects a provider with an explicitly empty TOML name.
    only.len == 0 || token_list::includes(only, name)
}

// The names of a language's servers. An override takes the language's name.
fn language_servers(language: const u8[:], user: const toml::Tree&, out: u8[>..]&) {
    for entry in server_rules.entries {
        if server_rules.bytes[entry.a..entry.program] == language {
            token_list::add(out, language);
            return;
        }
    }
    var override: u8[>..] = [];
    if env("GOOSE_HELIX_LSP", override) {
        if override.len > 0 { token_list::add(out, language); }
        return;
    }
    lsp::server_names(user, language, out);
}

fn configured_names(out: u8[>..]&) {
    var user = toml::Tree {};
    lsp::language_config(buffer.cwd, buffer.path, trusted.files, user);
    language_servers(buffer.language, user, out);
}

fn select_servers(arg: const u8[:], restart: bool, out: u8[>..]&) -> bool {
    var names: u8[>..] = [];
    if restart {
        configured_names(names);
        if names.len == 0 && (buffer.language.len == 0 || buffer.language == "text") {
            status("'lsp-restart': LSP not defined for the current document", event::Severity.Error);
            return false;
        }
    } else {
        for c in connections {
            if !c.client.focused || !rpc::attached(c.wire) { continue; }
            token_list::add(names, svc_pool::bytes(c.client.name));
        }
    }
    if arg.len == 0 {
        out.append(names);
        return true;
    }
    var missing: u8[>..] = [];
    var count = 0;
    var name: u8[>..] = [];
    var err: u8[>..] = [];
    var pos = 0;
    while pos < arg.len {
        let token = cmdline::next_token(arg, pos, false, true, name, err);
        if token.kind == cmdline::TokenKind.End { break; }
        if token.kind == cmdline::TokenKind.Invalid { status(err, event::Severity.Error); return false; }
        if token_list::includes(names, name) { token_list::add(out, name); continue; }
        if count > 0 { missing.append(", "); }
        count++;
        missing.append(name);
    }
    if count == 0 { return true; }
    var message: u8[>..] = [];
    format(message, if restart { "'lsp-restart': " } else { "'lsp-stop': " },
           if count > 1 { "Unknown language servers: " } else { "Unknown language server: " }, missing);
    status(message, event::Severity.Error);
    false
}

fn clear_marks(provider: i64) {
    let diagnostics .= edit_diagnostics();
    var count = 0;
    for entry in diagnostics.entries {
        if entry.server == provider { continue; }
        diagnostics.entries[count] = entry;
        count++;
    }
    diagnostics.entries.pop_n(diagnostics.entries.len - count);
    if count == 0 { diagnostics.data.clear(); }
}

// Editor.diagnostics keeps the reports of a server that the user stops or
// restarts. The pickers skip them, but they stay in the totals.
fn forget_reports(provider: i64) {
    let totals = report_counts.totals;
    remove_reports(provider);
    report_counts.totals = totals;
    clear_progress(provider);
    event::request_redraw(redraw);
}

fn clear_decorations(provider: i64) {
    lsp::remove_hints(hints, provider);
    clear_links(provider);
    lsp::clear_colors(colors, provider);
}

// Editor::language_servers forgets a server that exits, but its documents
// do not. They find another one when they are opened again, get another
// language or after :lsp-restart.
fn lose_connection(c: Connection) {
    clear_decorations(c.client.id);
    remove_highlights(-1, c.client.id);
    clear_marks(c.client.id);
    remove_reports(c.client.id);
    clear_progress(c.client.id);
    event::request_redraw(redraw);
    rpc::abandon(c.wire);
    lsp::reset(c.files);
}

fn vacant(c: Connection) -> bool {
    if c.wire.handle > 0 { return false; }
    if !c.wire.gone { return true; }
    for doc in documents { if associated(doc, c.client.id) { return false; } }
    true
}

// What remains in the open documents of a server that the editor closes. A
// restart leaves the old marks beside those of the new server, and without
// lsp.enable also the old server.
enum Leftover { Nothing, Marks, Server }

fn begin_close(c: Connection, leftover: Leftover = Leftover.Nothing) {
    send_changes(c);
    if c.client.id > 0 {
        clear_decorations(c.client.id);
        forget_reports(c.client.id);
        if leftover == Leftover.Nothing { clear_marks(c.client.id); }
        if leftover == Leftover.Server { lsp::force_shutdown(c.client, c.wire); return; }
        forget_provider(c.client.id);
    }
    lsp::force_shutdown(c.client, c.wire);
    lsp::reset(c.client);
    c.client.id = 0;
    lsp::reset(c.files);
}

fn queue_close(clients: Connection[:], only: const u8[:], batch: rpc::Closing[>..]&,
               leftover: Leftover = Leftover.Nothing) {
    for c in clients {
        if !matches_server(only, svc_pool::bytes(c.client.name)) { continue; }
        begin_close(c, leftover);
        batch.push(rpc::Closing { wire: c.wire, .. });
    }
}

fn close_connections(clients: Connection[:], only: const u8[:] = "", leftover: Leftover = Leftover.Nothing) {
    var batch: rpc::Closing[>..] = [];
    queue_close(clients, only, batch, leftover);
    rpc::close_many(batch);
    if leftover != Leftover.Server { return; }
    for entry in batch { entry.wire.gone = true; }
}

fn close_connection(c: Connection) { close_connections([c]); }

fn stop_servers() {
    close_connections(connections);
    reset_servers();
}

fn reset_servers() {
    let diagnostics .= edit_diagnostics();
    diagnostic::clear(diagnostics);
    remove_reports(-1);
    report_counts.totals = [0; 4];
    clear_progress();
    event::request_redraw(redraw);
}

fn open_document(c: Connection) {
    if foreground < 0 || !c.client.focused { return; }
    let id = stored(documents[foreground].language_id);
    if lsp::did_open(c.client, c.wire, buffer.uri, id, snapshot_text(), documents[foreground].number, buffer.version) {
        schedule_pull(c.client, c.wire, foreground);
        schedule_details(c.client, c.wire, foreground);
    }
}

fn open_hidden(c: Connection, index: i64) {
    let doc = documents[index];
    if lsp::notify_open(c.client, c.wire, stored(doc.uri), stored(doc.language_id), stored(doc.text), doc.number, doc.version) {
        schedule_pull(c.client, c.wire, index);
        schedule_details(c.client, c.wire, index);
    }
}

// Startup may complete after several buffer switches. The server sees the
// latest revision of each associated document exactly once at initialization.
fn open_associated(c: Connection) {
    var separate: i64[>..] = [];
    for doc, i in documents {
        let slot = pull_slot(i, c.client.id);
        if slot < 0 { continue; }
        if !lsp::add_workspace(c.client, c.wire, stored(doc.root), doc.named_root) {
            // A second document arrived before initialize completed and
            // this server needs a separate process for its workspace.
            providers(documents[i])[slot] = Association {};
            if i == foreground { c.client.focused = false; }
            separate.push(i);
        } else if i == foreground { open_document(c); }
        else { open_hidden(c, i); }
    }
    if separate.len == 0 { return; }
    var name: u8[>..] = [];
    token_list::add(name, svc_pool::bytes(c.client.name));
    var user = toml::Tree {};
    for i in separate {
        let doc = documents[i];
        lsp::language_config(stored(doc.cwd), stored(doc.file), doc.local, user);
        bind_document(i, user, name);
    }
}

// A document can have a different provider order from the active view.
fn document_provider(index: i64, method: lsp::Method) -> i64 {
    var chosen = -1;
    var priority = 0;
    for c, i in connections {
        let slot = pull_slot(index, c.client.id);
        if slot < 0 { continue; }
        let link = providers(documents[index])[slot];
        if !lsp::supports_document(c.client, method, link.features) { continue; }
        let rank = link.priority;
        if chosen < 0 || rank < priority {
            chosen = i;
            priority = rank;
        }
    }
    chosen
}

fn send_changes(c: Connection) {
    if foreground < 0 || !c.client.focused || !c.client.initialized || c.client.version == buffer.version ||
       svc_pool::bytes(c.client.uri) != buffer.uri { return; }
    let number = documents[foreground].number;
    let changes = changes_since(c.client.version);
    if c.client.sync == lsp::TextSync.Incremental && changes.len > 0 {
        let text = snapshot_through(changes[changes.len-1].b);
        let _ = lsp::did_change(c.client, c.wire, text, number, buffer.version, changes, delta.removed, snapshot_rows());
        return;
    }
    // This also goes to a server that missed an edit before the last one.
    let text = if c.client.sync == lsp::TextSync.None { "" } else { snapshot_text() };
    let _ = lsp::did_change(c.client, c.wire, text, number, buffer.version);
}

// Whether a server sees the edits of the focused document.
fn attached() -> bool {
    for c in connections { if c.client.focused { return true; } }
    false
}

fn incremental() -> bool {
    for c in connections {
        if c.client.focused && c.client.initialized && c.client.sync == lsp::TextSync.Incremental { return true; }
    }
    false
}

fn suspend_current() -> bool {
    let index = word_document();
    if index >= 0 {
        if buffer.slot >= 0 {
            release_bytes(documents[index].text);
            documents[index].text = TextSpan { slot: buffer.slot, .. };
        } else if !store_snapshot(index, snapshot_text()) { return false; }
        documents[index].version = buffer.version;
    }
    for c in connections {
        if !rpc::attached(c.wire) || !c.client.focused { continue; }
        send_changes(c);
        lsp::detach(c.client);
        c.client.focused = false;
    }
    foreground = -1;
    active_scratch = -1;
    true
}

fn leave_server(c: Connection, index: i64, revoke: bool = false) {
    var pending = 0;
    while pending < c.wire.pending.len {
        let item = rpc::pending(c.wire)[pending];
        if item.target == index { let _ = rpc::cancel(c.wire, item.id); }
        else { pending++; }
    }
    cancel_pull(c.client, c.wire, index);
    cancel_details(c.client, c.wire, index);
    if index == foreground && !revoke { send_changes(c); }
    if c.client.initialized { lsp::notify_close(c.wire, stored(documents[index].uri)); }
    if index == foreground { lsp::detach(c.client); c.client.focused = false; }
}

fn detach_document(index: i64, revoke: bool) {
    let doc = documents[index];
    for c in connections {
        if associated(doc, c.client.id) { leave_server(c, index, revoke); }
    }
    clear_links(-1, index);
    lsp::clear_colors(colors, -1, index);
    remove_document_diagnostics(stored(doc.file));
    var previous: u8[>..] = [];
    var ids: i64[>..] = [];
    if revoke {
        // release_document frees the associations before we scan for survivors.
        for link in providers(doc) { if link.id > 0 { ids.push(link.id); } }
        previous.append(stored(doc.root));
        remove_file_reports(stored(doc.file));
    }
    release_document(index);
    if revoke {
        // Close only processes which no longer serve any permitted open
        // document. Other roots may still use the same multi-root client.
        var closing: Connection[>..] = [];
        for c in connections {
            if !contains(ids, c.client.id) { continue; }
            var shared = false;
            var same_root = false;
            for other in documents {
                if !associated(other, c.client.id) { continue; }
                shared = true;
                if stored(other.root) == previous { same_root = true; break; }
            }
            if !shared { closing.push(c); }
            else if !same_root && doc.named_root { lsp::remove_workspace(c.client, c.wire, previous); }
        }
        close_connections(closing);
    }
}

// Registry::get finds a running server by its name alone. A changed command
// or setting takes effect with :lsp-restart.
fn matches_plan(c: Connection, plan: const lsp::ServerConfig&) -> bool {
    c.wire.handle > 0 && svc_pool::bytes(c.client.name) == plan.name
}

// :lsp-restart reports every startup failure together. Ignore absent
// executables during implicit startup and when restarting all providers.
root struct RestartReport {
    enabled: bool = false,
    explicit: bool = false,
    errors: u8[>..] = [],
}

fn startup_failure(report: RestartReport&, plan: const lsp::ServerConfig&) {
    if !report.enabled { return; }
    var executable: u8[>..] = [];
    let undefined = plan.program.len == 0;
    let missing = !undefined && !proc::which(plan.program, executable);
    if missing && !report.explicit { return; }
    if report.errors.len == 0 { report.errors.append("'lsp-restart': Error restarting language servers: "); }
    else { report.errors.append(", "); }
    if undefined { format(report.errors, "Language server '", plan.name, "' not defined"); }
    else if missing { format(report.errors, "command '", plan.program, "' not found: cannot find binary path"); }
    else { format(report.errors, "Failed to start '", plan.program, "'"); }
}

fn bind_provider(index: i64, plan: const lsp::ServerConfig&, dir: const u8[:], report: RestartReport&,
                 rank: i64 = 0) {
    if blocked(plan.name) { return; }
    if plan.program.len == 0 { startup_failure(report, plan); return; }
    if plan.require_root && !lsp::matches_roots(dir, plan.required_roots) { return; }
    var slot = -1;
    var shared = -1;
    var free = -1;
    for c, i in connections {
        if matches_plan(c, plan) && svc_pool::bytes(c.client.project) == stored(documents[index].project) {
            if svc_pool::bytes(c.client.cwd) == dir {
                if c.client.initialized && !lsp::add_workspace(c.client, c.wire, dir, documents[index].named_root) {
                    continue;
                }
                slot = i;
                break;
            }
            if (!c.client.initialized || c.client.multiple_folders) &&
               (shared < 0 || c.client.id < connections[shared].client.id) { shared = i; }
        }
        if free < 0 && vacant(c) { free = i; }
    }
    if slot < 0 && shared >= 0 {
        let c = connections[shared];
        // While initializing, remember the association but delay didOpen
        // until we know whether the process accepts a second workspace.
        if !c.client.initialized || lsp::add_workspace(c.client, c.wire, dir, documents[index].named_root) {
            slot = shared;
        }
    }
    if slot < 0 {
        slot = if free >= 0 { free } else { allocate_connection() };
        if !start_connection(connections[slot], plan, dir, documents[index].named_root) {
            startup_failure(report, plan);
            return;
        }
        svc_pool::add(connections[slot].client.project, stored(documents[index].project));
        connections[slot].client.focused = preferences.servers && index == foreground;
    }
    // :lsp-restart starts a server even if lsp.enable keeps documents from
    // using it for now.
    if !preferences.servers { return; }
    let c = connections[slot];
    let doc = documents[index];
    let linked = associated(doc, c.client.id);
    let features = lsp::plan_features(plan);
    associate(index, c.client.id, rank, features);
    if index == foreground {
        c.client.features = features;
        c.client.priority = rank;
        c.client.focused = true;
        if c.client.initialized && !linked { open_document(c); }
    } else if c.client.initialized && !linked { open_hidden(c, index); }
}

fn bind_document(index: i64, user: const toml::Tree&, only: const u8[:] = "") {
    var report = RestartReport {};
    bind_document(index, user, only, report);
}

fn bind_document(index: i64, user: const toml::Tree&, only: const u8[:], report: RestartReport&) {
    if !(preferences.servers || report.enabled) || !documents[index].servers { return; }
    let doc = documents[index];
    var lang: u8[>..] = [];
    lang.append(stored(doc.language));
    var dir: u8[>..] = [];
    // A separately approved project file in another workspace can
    // supply its own server. Keep that process inside its own workspace.
    let project = stored(doc.project);
    let base = if project.len > 0 { path::parent(path::parent(project)) } else { stored(doc.cwd) };
    let named = lsp::workspace_info(user, lang, stored(doc.file), base, dir, root_directories);
    documents[index].named_root = named;
    if stored(doc.root) != dir {
        release_bytes(doc.root);
        documents[index].root = retain_bytes(dir);
    }
    // Session-local overrides outrank user config and the default registry.
    for j in server_rules.entries.len {
        let o = server_rules.entries[server_rules.entries.len - j - 1];
        if server_rules.bytes[o.a..o.program] != lang { continue; }
        if !matches_server(only, lang) { return; }
        var plan = lsp::ServerConfig {};
        plan.name.append(lang);
        plan.program.append(server_rules.bytes[o.program..o.args]);
        plan.arguments.append(server_rules.bytes[o.args..o.b]);
        bind_provider(index, plan, dir, report);
        return;
    }
    var override: u8[>..] = [];
    if env("GOOSE_HELIX_LSP", override) {
        if override.len > 0 && matches_server(only, lang) {
            var plan = lsp::ServerConfig {};
            plan.name.append(lang);
            plan.program.append(override);
            bind_provider(index, plan, dir, report);
        }
        return;
    }
    var names: u8[>..] = [];
    lsp::server_names(user, lang, names);
    var rank = 0;
    var at = 0;
    while at < names.len {
        let name = token_list::next(names, at);
        rank++;
        if !matches_server(only, name) { continue; }
        var plan = lsp::ServerConfig {};
        lsp::configure(user, name, plan);
        lsp::language_features(user, lang, plan);
        bind_provider(index, plan, dir, report, rank);
    }
    // A provider reused from another language can occupy an earlier slot.
    // Always dispatch according to the active language's configured order.
    if index == foreground { prioritize_providers(); }
}

fn prioritize_providers() {
    fn weight(c: Connection) -> i64 {
        if !rpc::attached(c.wire) { return 1000001; }
        if !c.client.focused { return 1000000; }
        c.client.priority
    }
    sort(connections[..]) { a, b => weight(a) < weight(b) };
}

// Editor::launch_language_servers for a document that is already open. A
// server selected before and after keeps it open and hears nothing.
fn launch_document(index: i64, user: const toml::Tree&) {
    if !preferences.servers || !documents[index].servers { return; }
    let retired = -1;
    for &link in providers(documents[index]) { link.priority = retired; }
    bind_document(index, user);
    for c in connections {
        let slot = pull_slot(index, c.client.id);
        if slot < 0 { continue; }
        let link .= providers(documents[index])[slot];
        if link.priority != retired { continue; }
        leave_server(c, index);
        clear_links(c.client.id, index);
        release_bytes(link.pull.previous);
        link = Association {};
    }
    lsp::clear_colors(colors, -1, index);
    for c in connections { refresh_colors(c.client, c.wire, index); }
    if index == foreground { prioritize_providers(); }
}

// Make the running servers of a document that gains the focus serve it.
fn focus_providers(index: i64) {
    let doc = documents[index];
    if doc.version != buffer.version {
        compare_texts(doc.version, stored(doc.text), snapshot_text());
        delta.to = buffer.version;
    }
    for c in connections {
        let slot = pull_slot(index, c.client.id);
        if slot < 0 { continue; }
        let link = providers(doc)[slot];
        c.client.features = link.features;
        c.client.priority = link.priority;
        c.client.focused = true;
        if !c.client.initialized { continue; }
        lsp::attach(c.client, stored(doc.uri), doc.version);
        send_changes(c);
    }
    prioritize_providers();
}

// The configuration orders and filters the servers by name. One that it no
// longer lists still receives the changes of the document.
fn refresh_features(index: i64, user: const toml::Tree&) {
    for &link in providers(documents[index]) { if link.id > 0 { link.features = 0; } }
    var names: u8[>..] = [];
    lsp::server_names(user, stored(documents[index].language), names);
    var rank = 0;
    var at = 0;
    while at < names.len {
        let name = token_list::next(names, at);
        rank++;
        for c in connections {
            let slot = pull_slot(index, c.client.id);
            if slot < 0 || svc_pool::bytes(c.client.name) != name { continue; }
            var plan = lsp::ServerConfig {};
            plan.name.append(name);
            lsp::language_features(user, stored(documents[index].language), plan);
            let link .= providers(documents[index])[slot];
            link.features = lsp::plan_features(plan);
            link.priority = rank;
        }
    }
}

// :set-language starts and leaves servers. A language that changes with the
// configuration does neither.
fn change_language(index: i64, language: const u8[:], text: const u8[:]) {
    let doc = documents[index];
    var user = toml::Tree {};
    lsp::language_config(stored(doc.cwd), stored(doc.file), doc.local, user);
    configure_document(index, language, user);
    index_document_words(index, documents[index].indexed && index_enabled(documents[index]));
    if reconfiguring { refresh_features(index, user); } else { launch_document(index, user); }
    if index == foreground {
        for c in connections {
            let slot = pull_slot(index, c.client.id);
            if slot < 0 { continue; }
            c.client.features = providers(documents[index])[slot].features;
            c.client.priority = providers(documents[index])[slot].priority;
        }
        prioritize_providers();
    }
    remove_document_diagnostics(stored(documents[index].file));
    restore_diagnostics(index, text);
}

// A document that is open without a server, or whose server was replaced,
// still shows the marks of the old one. The gutter does not.
fn serves_diagnostics(index: i64, provider: i64) -> bool {
    let slot = pull_slot(index, provider);
    slot >= 0 && lsp::has_feature(providers(documents[index])[slot].features, lsp::Feature.Diagnostics)
}

// helix-term/src/commands/typed.rs::lsp_restart. Every document that lists a
// restarted server looks for all of its servers again.
fn restart_servers(names: const u8[:], explicit: bool) {
    if foreground < 0 || !documents[foreground].servers { return; }
    var user = toml::Tree {};
    lsp::language_config(buffer.cwd, buffer.path, trusted.files, user);
    var report = RestartReport { enabled: true, explicit: explicit, .. };
    var at = 0;
    while at < names.len {
        let start = at;
        let _ = token_list::next(names, at);
        bind_document(foreground, user, names[start..at], report);
    }
    if report.errors.len > 0 { status(report.errors, event::Severity.Error); }
    for doc, i in documents {
        if doc.version < 0 || !doc.servers || doc.scratch >= 0 { continue; }
        lsp::language_config(stored(doc.cwd), stored(doc.file), doc.local, user);
        if i == foreground || lists_server(doc, user, names) { launch_document(i, user); }
    }
}

fn lists_server(doc: OpenDocument, user: const toml::Tree&, names: const u8[:]) -> bool {
    var listed: u8[>..] = [];
    language_servers(stored(doc.language), user, listed);
    var at = 0;
    while at < listed.len {
        if token_list::includes(names, token_list::next(listed, at)) { return true; }
    }
    false
}

// Requests that are answered with one or more places.
fn locates(method: lsp::Method) -> bool {
    match method {
        GotoDefinition => true, GotoDeclaration => true, GotoImplementation => true, GotoTypeDefinition => true,
        References => true,
        _ => false,
    }
}

// The Rust commands that show a list, a popup or a location use whichever
// answer arrives, even after an edit or in another file.
fn outlives_edits(r: rpc::Request) -> bool {
    match r.method {
        Hover => true, DocumentSymbol => true, Rename => true, SignatureHelp => true,
        DocumentHighlight => r.purpose == rpc::Purpose.Command,
        CodeAction => r.purpose == rpc::Purpose.Command,
        _ => locates(r.method),
    }
}

// Other interactive requests belong to the current view. An explicit
// formatter instead stays attached to the document it was issued against.
fn stale_request(r: rpc::Request) -> bool {
    if r.version < 0 || outlives_edits(r) { return false; }
    if r.target < 0 { return r.version != buffer.version; }
    r.target >= documents.len || documents[r.target].version != r.version
}

// Helix tells a server to stop only for the requests that it may repeat on
// every key. The answers to the others are dropped when they arrive.
fn cancel_stale(c: Connection) {
    var i = 0;
    while i < c.wire.pending.len {
        let pending = rpc::pending(c.wire)[i];
        let repeats = pending.method == lsp::Method.Completion || pending.method == lsp::Method.WorkspaceSymbol ||
                      pending.method == lsp::Method.ResolveCompletionItem;
        if repeats && stale_request(pending) {
            let _ = rpc::cancel(c.wire, pending.id);
        } else { i++; }
    }
}

fn file_event(file: const u8[:], change: lsp::FileChange) {
    if !file_permitted(file) { return; }
    var path: u8[>..] = [];
    path.append(file);
    for c in connections {
        if c.client.initialized { lsp::file_event(c.wire, c.files, path, change); }
    }
}

fn did_move(origin: const u8[:], target: const u8[:], directory: bool, on_disk: bool) {
    if !file_permitted(origin) || !file_permitted(target) { return; }
    var old: u8[>..] = [];
    var file: u8[>..] = [];
    old.append(origin);
    file.append(target);
    for c in connections {
        if !c.client.initialized { continue; }
        lsp::file_operation(c.wire, svc_pool::bytes(c.client.capabilities), "didRename", lsp::Notification.DidRenameFiles,
                            file, old, directory);
    }
    if !on_disk { return; }
    file_event(old, lsp::FileChange.Deleted);
    file_event(file, lsp::FileChange.Created);
}

fn did_create(path: const u8[:], directory: bool = false, overwrite: bool = false) {
    if !file_permitted(path) { return; }
    var file: u8[>..] = [];
    file.append(path);
    for c in connections {
        if !c.client.initialized { continue; }
        lsp::file_operation(c.wire, svc_pool::bytes(c.client.capabilities), "didCreate", lsp::Notification.DidCreateFiles,
                            file, "", directory);
    }
    file_event(file, if overwrite { lsp::FileChange.Changed } else { lsp::FileChange.Created });
}

fn did_delete(path: const u8[:], directory: bool = false) {
    if !file_permitted(path) { return; }
    var file: u8[>..] = [];
    file.append(path);
    for c in connections {
        if !c.client.initialized { continue; }
        lsp::file_operation(c.wire, svc_pool::bytes(c.client.capabilities), "didDelete", lsp::Notification.DidDeleteFiles,
                            file, "", directory);
    }
    file_event(file, lsp::FileChange.Deleted);
}
