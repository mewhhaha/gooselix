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
    meta: rpc::Request, provider: i64, a: i64 = 0, b: i64 = 0,
    queue: CompletionQueue = CompletionQueue {}, stored: RowStorage = RowStorage {},
}
var answers: Answer[>..] = [];
// Only one generation per method can be live. Hover pages and equally
// ranked actions preserve arrival order. The other result sets are joined
// in configured provider order.
var waiting_hover: u8[>..] = [];
var waiting_actions = Actions {};
var next_group = 1;

fn multiple(method: const u8[:]) -> bool {
    method == req::GotoDefinition || method == req::GotoDeclaration ||
    method == req::GotoImplementation || method == req::GotoTypeDefinition ||
    method == req::References || method == req::HoverRequest || method == req::Completion ||
    method == req::CodeActionRequest || method == req::DocumentSymbolRequest ||
    method == req::WorkspaceSymbolRequest
}

fn clear_groups(keep_completion: bool = false) {
    var count = 0;
    for i in answers.len {
        var entry = answers[i];
        if keep_completion && entry.meta.method == req::Completion {
            answers[count] = entry;
            count++;
        } else { reset_queue(entry.queue); release_rows(entry.stored); }
    }
    answers.pop_n(answers.len - count);
    waiting_hover.clear();
    waiting_actions.entries.clear();
    waiting_actions.bytes.clear();
}

fn discard_group(method: const u8[:]) {
    var count = 0;
    if method == req::HoverRequest { waiting_hover.clear(); }
    if method == req::CodeActionRequest {
        waiting_actions.entries.clear();
        waiting_actions.bytes.clear();
    }
    for i in answers.len {
        var entry = answers[i];
        if entry.meta.method == method { reset_queue(entry.queue); release_rows(entry.stored); continue; }
        answers[count] = entry;
        count++;
    }
    answers.pop_n(answers.len - count);
}

fn collect(c: Connection, meta: rpc::Request, value: json::Node?) {
    var item = Answer { meta: meta, provider: c.client.id, .. };
    if meta.method == req::Completion {
        if rpc::nonnull(value) && !cache_response(item.queue, Response { c.client.id, value }, meta.cursor) {
            reset_queue(item.queue);
            item.queue.provider = 0;
        }
    } else if meta.method == req::HoverRequest {
        var body: u8[>..] = [];
        lsp::hover(value, body);
        if waiting_hover.len + body.len <= unix::document_limit() {
            item.a = waiting_hover.len;
            waiting_hover.append(body);
            item.b = waiting_hover.len;
        } else { status("Hover documentation exceeds memory limit", event::Severity.Error); }
    } else if meta.method == req::CodeActionRequest {
        item.a = waiting_actions.entries.len;
        append_actions(c, value, waiting_actions);
        item.b = waiting_actions.entries.len;
    } else { collect_rows(c, meta, value, item.stored); }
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
    let symbols = r.method == req::DocumentSymbolRequest || r.method == req::WorkspaceSymbolRequest;
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let actions = r.method == req::CodeActionRequest;
    let docs = r.method == req::HoverRequest;
    let completion = r.method == req::Completion;
    if workspace && !current_symbols(r.context) { return; }
    if docs || actions {
        // The Rust FuturesUnordered collector preserves arrival order for
        // hovers and equally ranked actions.
        if docs { begin_hover(); }
        var retained = 0;
        for answer in answers {
            if answer.meta.generation != r.generation || answer.a == answer.b { continue; }
            for c in connections {
                if c.client.id != answer.provider { continue; }
                if docs {
                    append_hover_page(svc_pool::bytes(c.client.name), waiting_hover[answer.a..answer.b]);
                } else {
                    for i in answer.a..answer.b {
                        waiting_actions.entries[retained] = waiting_actions.entries[i];
                        retained++;
                    }
                }
                break;
            }
        }
        if docs { show_hover(0); } else {
            waiting_actions.entries.pop_n(waiting_actions.entries.len - retained);
            display_actions(waiting_actions);
        }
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
            append_rows(answer.stored);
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
