// helix-term/src/commands/lsp.rs polls a set of language servers concurrently.
// Keep the provider with each response so a UTF-8 server and a UTF-16 server
// can participate in the same picker. Slow or failed providers do not block
// the terminal loop. A repeated command supersedes only its own previous set.
namespace svc;

import lsp.symbols;
import lsp.projected;
import lsp.hover;
import lsp.action;
import lsp.completion;

namespace req = lsp_request;

struct Answer {
    meta: rpc::Request, provider: i64, a: i64, b: i64,
    queue: CompletionQueue = CompletionQueue {}, stored: RowStorage = RowStorage {},
}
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
    for &entry in answers { reset_queue(entry.queue); release_rows(entry.stored); }
    answers.clear();
    answer_bytes.clear();
}

fn discard_group(method: const u8[:]) {
    var count = 0;
    var size = 0;
    for i in answers.len {
        var entry = answers[i];
        if entry.meta.method == method { reset_queue(entry.queue); release_rows(entry.stored); continue; }
        let length = entry.b - entry.a;
        if size < entry.a {
            answer_bytes[size..size + length].move_from(answer_bytes[entry.a..entry.b]);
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
    var item = Answer { meta: meta, provider: c.client.id, a: a, b: a, .. };
    if meta.method == req::Completion && rpc::nonnull(value) {
        if !cache_response(item.queue, Response { c.client.id, value }, meta.cursor) {
            reset_queue(item.queue);
            item.queue.provider = 0;
        }
    } else if has_rows(c, meta) {
        rows.ready = false;
        retain_rows(item.stored);
    } else if value {
        rpc::value(answer_bytes, value);
        item.b = answer_bytes.len;
    }
    answers.push(item);
}

fn pending(group: i64) -> bool {
    for c in connections {
        for r in rpc::pending(c.wire) { if r.generation == group { return true; } }
    }
    false
}

fn display_group(r: rpc::Request) {
    if r.version != buffer.version { return; }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let symbols = r.method == req::DocumentSymbolRequest || r.method == req::WorkspaceSymbolRequest;
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let actions = r.method == req::CodeActionRequest;
    let docs = r.method == req::HoverRequest;
    var choices: Action[>..] = [];
    let completion = r.method == req::Completion;
    if workspace && !current_symbols(r.context) { return; }
    if docs || actions {
        // The Rust FuturesUnordered collector preserves arrival order for
        // hovers and equally ranked actions.
        if docs { begin_hover(); }
        for answer in answers {
            if answer.meta.generation != r.generation || answer.a == answer.b { continue; }
            for c in connections {
                if c.client.id != answer.provider { continue; }
                let value, err = json::parse(answer_bytes[answer.a..answer.b], parsed, decoded);
                if err.len == 0 {
                    if docs { append_hover(svc_pool::bytes(c.client.name), value); }
                    else { append_actions(c.client.id, value, choices); }
                }
                break;
            }
        }
        if docs { show_hover(0); } else { display_actions(choices); }
        return;
    }
    if completion {
        // Options are already decoded in their provider's encoding and
        // sorted at display time in configured order, independent of arrival.
        clear_completion_cache();
        filter_auto = r.context == 1;
        for c in connections {
            if !c.client.initialized { continue; }
            for &answer in answers {
                if answer.meta.generation != r.generation || c.client.id != answer.provider ||
                   answer.queue.provider == 0 { continue; }
                completion_queues.push(answer.queue);
                answer.queue = CompletionQueue {};
            }
        }
        show_completions(r.cursor, filter_auto);
        return;
    }
    if symbols { begin_symbols(workspace, workspace && r.context != 0); }
    else { begin_menu("Locations", buffer.version); }
    for c in connections {
        for answer in answers {
            if answer.meta.generation != r.generation || c.client.id != answer.provider ||
               !c.client.initialized { continue; }
            if answer.stored.items.len > 0 { append_rows(answer.stored); continue; }
            if answer.a == answer.b { continue; }
            let value, err = json::parse(answer_bytes[answer.a..answer.b], parsed, decoded);
            if err.len > 0 { continue; }
            if symbols { append_symbols(c, value, workspace); }
            else { append_locations(c, value); }
        }
    }
    if symbols { finish_symbols(); }
    else { finish_locations(r.method); }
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
