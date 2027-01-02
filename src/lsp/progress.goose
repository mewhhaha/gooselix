// helix-lsp/src/lib.rs::LspProgressMap and the client-side status handling
// in helix-term/src/application.rs. Token identity includes its JSON type.
namespace svc;

import lsp.pull;
import lsp_types.progress;
import lsp.result;
import platform.linux;

struct Work {
    provider: i64,
    number: i64 = 0, numeric: bool = false,
    token: svc_pool::Span = svc_pool::Span {},
    title: svc_pool::Span = svc_pool::Span {},
    begun: bool = false, started: i64 = -1,
}

var progress: Work[>..] = [];
var work_bytes = slice_pool<u8> {};
var prompting = false;

fn prompt_active(active: bool) { prompting = active; }

fn work_index(provider: i64, token: lsp::ProgressToken, create: bool) -> i64 {
    let name = token.name;
    let numeric = token.numeric;
    let id = token.number;
    var start = -1;
    for work, i in progress {
        if work.provider != provider { continue; }
        start = work.started;
        if work.numeric != numeric { continue; }
        if numeric { if work.number == id { return i; } }
        else if svc_pool::view(work_bytes, work.token) == name { return i; }
    }
    if !create || progress.len >= unix::document_limit() / 96 { return -1; }
    var entry = Work { provider: provider, number: id, numeric: numeric, started: start, .. };
    if !numeric {
        if !svc_pool::reserve(work_bytes, entry.token, name.len, unix::document_limit()) { return -1; }
        svc_pool::replace(work_bytes, entry.token, name);
    }
    progress.push(entry);
    progress.len - 1
}

fn clear_progress(provider: i64 = -1, index: i64 = -1) {
    var count = 0;
    for entry, i in progress {
        if (provider < 0 || provider == entry.provider) && (index < 0 || index == i) {
            svc_pool::release(work_bytes, progress[i].token);
            svc_pool::release(work_bytes, progress[i].title);
        } else {
            progress[count] = entry;
            count++;
        }
    }
    progress.pop_n(progress.len - count);
}

fn spinner_ms(file: const u8[:]) -> i64 {
    if progress.len == 0 { return -1; }
    let index = document_index(file);
    if index < 0 { return -1; }
    var selected = -1;
    var priority = 0;
    for link in providers(documents[index]) {
        if link.id <= 0 || (selected >= 0 && link.priority >= priority) { continue; }
        for work in progress {
            if work.provider != link.id || work.started < 0 { continue; }
            selected = work.started;
            priority = link.priority;
            break;
        }
    }
    if selected < 0 { return -1; }
    max(0, rpc::now() - selected)
}

// Only workDoneProgress/create starts a spinner. A concurrent token keeps
// the same start time even after the first token finishes.
fn create_progress(provider: i64, params: json::WireNode?) -> bool {
    let token, valid = lsp::progress_token(params, true);
    if !valid { return false; }
    let index = work_index(provider, token, true);
    if index < 0 { return true; }
    progress[index].begun = false;
    svc_pool::release(work_bytes, progress[index].title);
    if progress[index].started < 0 {
        let start = rpc::now();
        for &work in progress {
            if work.provider == provider { work.started = start; }
        }
    }
    event::request_redraw(redraw);
    true
}

fn progress_status(client: const lsp::Client&, index: i64, message: const u8[:], present: bool,
                   percentage: i64) {
    let name = svc_pool::bytes(client.name);
    let title = index >= 0 && progress[index].begun;
    if !title && !present && percentage < 0 { return; }
    if name.len + message.len + (if title { progress[index].title.len } else { 0 }) >
       unix::document_limit() - messages.bytes.len - 64 { return; }
    var line: u8[>..] = [];
    format(line, name, ": ");
    if percentage >= 0 {
        if percentage < 10 { line.push(' '); }
        format(line, percentage, "% ");
    }
    if title {
        line.append(svc_pool::view(work_bytes, progress[index].title));
        if present { line.append(" ⋅ "); }
    }
    if present { line.append(message); }
    status(line);
}

fn work_done(client: lsp::Client&, params: json::WireNode?) {
    if prompting { return; }
    let token, valid = lsp::progress_token(params, false);
    if !valid { return; }
    let value, stage = lsp::progress_value(params);
    if stage == lsp::Stage.Invalid { return; }
    let index = work_index(client.id, token, stage == lsp::Stage.Begin);
    if stage == lsp::Stage.Begin && index >= 0 {
        let title = rpc::string(value, "title");
        let entry .= progress[index];
        entry.begun = svc_pool::reserve(work_bytes, entry.title, title.len, unix::document_limit());
        if entry.begun { svc_pool::replace(work_bytes, entry.title, title); }
    }
    let message, present = json::as_string(json::member(value, "message"));
    if stage == lsp::Stage.End && !present {
        // Preserve the order of earlier statuses queued in this poll.
        let _ = event::report(messages, "");
    } else if preferences.progress {
        let percentage = if stage == lsp::Stage.End { -1 } else { rpc::integer(value, "percentage", -1) };
        progress_status(client, index, message, present, percentage);
    }
    if stage == lsp::Stage.End {
        if index >= 0 { clear_progress(client.id, index); }
        var active = false;
        for entry in progress { if entry.provider == client.id { active = true; break; } }
        if !active && lsp::offers(client, lsp::Method.DocumentDiagnostic) { event::schedule(client.all_pulls, rpc::now(), 0); }
    }
    event::request_redraw(redraw);
}
