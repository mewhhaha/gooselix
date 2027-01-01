// helix-term/src/commands/lsp.rs polls a set of language servers concurrently.
// Keep the provider with each response so a UTF-8 server and a UTF-16 server
// can participate in the same picker. Slow or failed providers do not block
// the terminal loop. A repeated command does not supersede the previous one:
// each set of answers is shown once it is complete.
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
// Hover pages and equally ranked actions preserve arrival order. The other
// result sets are joined in configured provider order. Several generations
// of hovers and actions share these buffers until the last one is shown.
var waiting_hover: u8[>..] = [];
var waiting_actions = Actions {};
var next_group = 1;

// helix-term/src/handlers/completion/request.rs batches the first replies
// for 100 ms. Later providers join the visible menu as they finish.
struct CompletionWindow {
    meta: rpc::Request = rpc::Request {}, deadline: i64 = -1,
    local_due: i64 = -1, published: bool = false, paths: bool = false,
}
var completion_window = CompletionWindow {};

fn holding_paths() -> bool { completion_window.paths && !completion_window.published }

fn start_completion_group(group: i64, cursor: i64, auto: bool, words: bool, paths: bool) {
    // The Rust JoinSet starts directory enumeration alongside the server
    // requests. Hold a fast path response for the same 100 ms as an LSP
    // reply, without touching a menu that still owns the previous snapshot.
    let prepare = paths && menu_count() == 0;
    if prepare { cache_paths(cursor, true, true); }
    completion_window = CompletionWindow {
        meta: rpc::Request { method: req::Completion, generation: group, cursor: cursor,
                             version: buffer.version, context: if auto { 1 } else { 0 }, .. },
        local_due: if words || (prepare && path_count > 0) { rpc::now() + 100 } else { -1 },
        paths: prepare, ..
    };
}

fn completion_timeout(limit: i64, now: i64) -> i64 {
    var delay = limit;
    if completion_window.deadline >= 0 { delay = min(delay, max(0, completion_window.deadline - now)); }
    if completion_window.local_due >= 0 { delay = min(delay, max(0, completion_window.local_due - now)); }
    delay
}

fn multiple(method: const u8[:]) -> bool {
    method == req::GotoDefinition || method == req::GotoDeclaration ||
    method == req::GotoImplementation || method == req::GotoTypeDefinition ||
    method == req::References || method == req::HoverRequest || method == req::Completion ||
    method == req::CodeActionRequest || method == req::DocumentSymbolRequest ||
    method == req::WorkspaceSymbolRequest
}

fn clear_groups() {
    completion_window = CompletionWindow {};
    for &entry in answers { reset_queue(entry.queue); release_rows(entry.stored); }
    answers.clear();
    waiting_hover.clear();
    waiting_actions.entries.clear();
    waiting_actions.bytes.clear();
}

// Forget the answers to one method, or only those to one command.
fn discard_answers(method: const u8[:], generation: i64 = 0) {
    var count = 0;
    var left = false;
    for i in answers.len {
        var entry = answers[i];
        if entry.meta.method == method {
            if generation == 0 || entry.meta.generation == generation {
                reset_queue(entry.queue);
                release_rows(entry.stored);
                continue;
            }
            left = true;
        }
        answers[count] = entry;
        count++;
    }
    answers.pop_n(answers.len - count);
    if left { return; }
    if method == req::HoverRequest { waiting_hover.clear(); }
    if method == req::CodeActionRequest {
        waiting_actions.entries.clear();
        waiting_actions.bytes.clear();
    }
}

fn discard_group(method: const u8[:], keep_window: bool = false) {
    if method == req::Completion && !keep_window { completion_window = CompletionWindow {}; }
    discard_answers(method);
}

fn collect(c: Connection, meta: rpc::Request, value: json::WireNode?) {
    var item = Answer { meta: meta, provider: c.client.id, .. };
    if meta.method == req::Completion {
        if rpc::nonnull(value) && !cache_response(item.queue, Response { c.client.id, value }, meta.cursor) {
            reset_queue(item.queue);
            item.queue.provider = 0;
        }
        if meta.generation == completion_window.meta.generation && completion_window.deadline < 0 &&
           (item.queue.items.len > 0 || item.queue.incomplete) {
            completion_window.deadline = rpc::now() + 100;
        }
    } else if meta.method == req::HoverRequest {
        var body: u8[>..] = [];
        let found = lsp::hover_result(value) && rpc::nonnull(value);
        if found { lsp::hover(value, body); }
        if !found { item.a = -1; item.b = -1; }
        else if waiting_hover.len + body.len <= unix::document_limit() {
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
    if stale_request(r) { return; }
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
        var chosen = Actions {};
        for answer in answers {
            if answer.meta.generation != r.generation || (if docs { answer.a < 0 } else { answer.a == answer.b }) { continue; }
            for c in connections {
                if c.client.id != answer.provider { continue; }
                if docs {
                    append_hover_page(svc_pool::bytes(c.client.name), waiting_hover[answer.a..answer.b]);
                } else {
                    chosen.entries.append(waiting_actions.entries[answer.a..answer.b]);
                }
                break;
            }
        }
        if docs { show_hover(0); } else {
            chosen.bytes.append(waiting_actions.bytes);
            display_actions(chosen);
        }
        return;
    }
    if completion {
        // Options are already decoded in their provider's encoding and
        // sorted at display time in configured order, independent of arrival.
        let append = completion_window.published && r.generation == completion_window.meta.generation;
        var queues: CompletionQueue[>..] = [];
        for c in connections {
            if !c.client.initialized { continue; }
            if append {
                for &queue in completion_queues {
                    if queue.provider == c.client.id { queues.push(queue); queue = CompletionQueue {}; }
                }
            }
            for &answer in answers {
                if answer.meta.generation != r.generation || c.client.id != answer.provider ||
                   answer.queue.provider == 0 { continue; }
                queues.push(answer.queue);
                answer.queue = CompletionQueue {};
            }
        }
        clear_completion_cache();
        completion_queues.append(queues);
        filter_auto = r.context == 1;
        if append {
            if filter_version != buffer.version || filter_cursor != r.cursor { filter_word(r.cursor); }
            render_completions(r.cursor, false);
            result.refresh_menu = true;
        } else { show_completions(r.cursor, filter_auto, completion_window.paths); }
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

fn resume_completions() -> bool {
    let r = completion_window.meta;
    if r.generation == 0 { return false; }
    if holding_paths() && receive_paths() {
        path_count = path_options.len;
        if path_count > 0 && completion_window.local_due < 0 { completion_window.local_due = rpc::now() + 100; }
    }
    let more = pending(r.generation);
    let waiting = more || (holding_paths() && path_work::active());
    let received = completion_window.deadline >= 0;
    if waiting && !((completion_window.published && received) || completion_timeout(1, rpc::now()) == 0) {
        return false;
    }
    // A provider can fail or return an empty array after an earlier menu
    // was displayed. Keep the existing menu and its selection in that case.
    if !completion_window.published || received {
        display_group(r);
        completion_window.published = completion_queues.len > 0 || menu_count() > 0 || awaiting_local_completion();
    }
    completion_window.local_due = -1;
    completion_window.deadline = -1;
    discard_group(req::Completion, more);
    true
}

fn resume_group() {
    if busy() || resume_completions() { return; }
    for i in answers.len {
        let r = answers[i].meta;
        if r.generation == completion_window.meta.generation || pending(r.generation) { continue; }
        display_group(r);
        discard_answers(r.method, r.generation);
        return;
    }
}
