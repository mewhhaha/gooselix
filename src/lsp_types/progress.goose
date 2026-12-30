// Progress tokens are scoped to a single process or adapter.
namespace rpc;

import lsp.jsonrpc;
import core.chars;

struct Progress {
    token: u8[..256] = "",
    title: u8[..512] = "",
    message: u8[..1024] = "",
    percentage: i64 = -1,
}

fn progress_index(tasks: const Progress[:], token: const u8[:]) -> i64 {
    for entry, i in tasks { if entry.token == token { return i; } }
    -1
}

fn create_progress(tasks: Progress[>..]&, token: const u8[:]) -> i64 {
    let existing = progress_index(tasks, token);
    if existing >= 0 { return existing; }
    if token.len > 256 || tasks.len >= 128 { return -1; }
    var p = Progress {};
    p.token.append(token);
    tasks.push(p);
    tasks.len - 1
}

fn update_progress(tasks: Progress[>..]&, token: const u8[:], kind: const u8[:],
                   value: json::WireNode?, out: u8[>..]&, debug: bool = false) {
    let i = if kind == "begin" { create_progress(tasks, token) } else { progress_index(tasks, token) };
    if i < 0 { return; }
    var task = tasks[i];
    let title = string(value, "title");
    if title.len > 0 {
        task.title.clear();
        task.title.append(title[..hx::floor_char(title, 512)]);
    }
    let message, present = json::as_string(json::member(value, "message"));
    if present {
        task.message.clear();
        task.message.append(message[..hx::floor_char(message, 1024)]);
    }
    task.percentage = integer(value, "percentage", task.percentage);
    if debug { out.append("Debug: "); }
    out.append(task.title);
    if task.message.len > 0 { format(out, " - ", task.message); }
    if kind == "end" {
        if task.message.len == 0 { out.append(" finished"); }
        tasks[i] = tasks[tasks.len - 1];
        tasks.pop_n(1);
    } else {
        if task.percentage >= 0 { format(out, " (", task.percentage, "%)"); }
        tasks[i] = task;
    }
}
