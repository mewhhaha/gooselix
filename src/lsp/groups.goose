// helix-term/src/commands/lsp.rs polls a set of language servers concurrently.
// Keep the provider with each response so a UTF-8 server and a UTF-16 server
// can participate in the same picker. Slow or failed providers do not block
// the terminal loop. A repeated command supersedes only its own previous set.
namespace svc;

import lsp.symbols;
import lsp.hover;
import lsp.completion;

namespace req = lsp_request;

struct Answer { meta: rpc::Request, provider: i64, a: i64, b: i64 }
var answers: Answer[>..] = [];
var answer_bytes: u8[>..] = [];
var next_group = 1;

fn multiple(method: const u8[:]) -> bool {
    method == req::GotoDefinition || method == req::GotoDeclaration ||
    method == req::GotoImplementation || method == req::GotoTypeDefinition ||
    method == req::References || method == req::HoverRequest || method == req::Completion ||
    method == req::CodeActionRequest || method == req::DocumentSymbolRequest ||
    method == req::WorkspaceSymbolRequest
}

fn clear_groups() {
    answers.clear();
    answer_bytes.clear();
}

fn discard_group(method: const u8[:]) {
    var count = 0;
    var size = 0;
    for i in answers.len {
        var entry = answers[i];
        if entry.meta.method == method { continue; }
        let length = entry.b - entry.a;
        if size < entry.a {
            for j in length { answer_bytes[size + j] = answer_bytes[entry.a + j]; }
        }
        entry.a = size;
        size += length;
        entry.b = size;
        answers[count] = entry;
        count++;
    }
    answers.pop_n(answers.len - count);
    answer_bytes.resize(size, 0);
}

fn collect(c: Connection, meta: rpc::Request, value: json::Node?) {
    let a = answer_bytes.len;
    if value { rpc::value(answer_bytes, value); }
    answers.push(Answer { meta, c.client.id, a, answer_bytes.len });
}

fn pending(group: i64) -> bool {
    for c in connections {
        for r in c.wire.pending { if r.generation == group { return true; } }
    }
    false
}

fn append_actions(c: Connection, items: json::Node?) {
    var action .= rpc::first(items);
    while action {
        if !rpc::nonnull(json::member(action, "disabled")) {
            var bytes: u8[>..] = [];
            rpc::value(bytes, action);
            add_item(rpc::string(action, "title"), Item { kind: ItemKind.CodeAction, provider: c.client.id, .. }, bytes);
        }
        action .= action.next;
    }
}

fn display_group(r: rpc::Request) {
    if r.version != buffer.version { return; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    var sources: Response[>..] = [];
    let symbols = r.method == req::DocumentSymbolRequest || r.method == req::WorkspaceSymbolRequest;
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let actions = r.method == req::CodeActionRequest;
    let docs = r.method == req::HoverRequest;
    let completion = r.method == req::Completion;
    if workspace && !current_symbols(r.context) { return; }
    if docs {
        // The Rust FuturesUnordered collector preserves arrival order for
        // hovers. Other pickers still honor configured provider priorities.
        begin_hover();
        for answer in answers {
            if answer.meta.generation != r.generation || answer.a == answer.b { continue; }
            for c in connections {
                if c.client.id != answer.provider { continue; }
                let value, err = json::parse(answer_bytes[answer.a..answer.b], parsed, decoded);
                if err.len == 0 { append_hover(c.client.name, value); }
                break;
            }
        }
        show_hover(0);
        return;
    }
    if actions { begin_menu("Code actions", buffer.version); }
    else if symbols { begin_symbols(workspace, workspace && r.context != 0); }
    else if !completion { begin_menu("Locations", buffer.version); }
    for c in connections {
        for answer in answers {
            if answer.meta.generation != r.generation || c.client.id != answer.provider ||
               answer.a == answer.b || !c.client.initialized { continue; }
            let value, err = json::parse(answer_bytes[answer.a..answer.b], parsed, decoded);
            if err.len > 0 { continue; }
            if completion { sources.push(Response { c.client.id, value }); }
            else if symbols { append_symbols(c, value, workspace); }
            else if actions { append_actions(c, value); }
            else { append_locations(c, value); }
        }
    }
    if completion { completions(sources, r.cursor, r.context == 1); }
    else if symbols { finish_symbols(); }
    else if actions {
        if menu.items.len == 0 { status("No code actions available"); }
    } else { finish_locations(); }
}

fn resume_group() {
    if busy() { return; }
    for i in answers.len {
        let r = answers[i].meta;
        if pending(r.generation) { continue; }
        display_group(r);
        discard_group(r.method);
        return;
    }
}
