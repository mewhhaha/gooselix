// helix-term/src/handlers/completion/request.rs and ui/completion.rs.
// A response belongs to its provider's document revision. Retain the
// server payload verbatim for completionItem/resolve and track cursor
// positions separately, so editing the filter cannot shift a stale edit.
namespace svc;

import lsp.connections;
import lsp_types.completion;

struct Response { provider: i64, value: json::Node? }
struct CompletionSpan { a: i64, b: i64 }
struct CachedCompletion {
    label: CompletionSpan, filter: CompletionSpan, sort_key: CompletionSpan,
    kind: i64, preselect: bool, encoded: CompletionSpan,
}

root struct CompletionQueue {
    provider: i64 = 0, incomplete: bool = false,
    data: u8[>..] = [], items: CachedCompletion[>..] = [],
    shifts: lsp::CompletionShift[>..] = [],
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
}

struct QueueSlot { list: CompletionQueue& }
var completions1 = CompletionQueue {};
var completions2 = CompletionQueue {};
var completions3 = CompletionQueue {};
var completions4 = CompletionQueue {};
var completions5 = CompletionQueue {};
var completion_slots = [
    QueueSlot { completions1 }, QueueSlot { completions2 }, QueueSlot { completions3 },
    QueueSlot { completions4 }, QueueSlot { completions5 },
];
var completion_count: i64 = 0;
var filter_version: i64 = -1;
var filter_cursor: i64 = -1;
var filter_text: u8[>..] = [];
var filter_auto = false;

fn retain_field(queue: CompletionQueue&, text: const u8[:]) -> CompletionSpan {
    let a = queue.data.len;
    queue.data.append(text);
    CompletionSpan { a, queue.data.len }
}

fn cached_field(queue: const CompletionQueue&, span: CompletionSpan) -> const u8[:] {
    queue.data[span.a..span.b]
}

fn reset_queue(queue: CompletionQueue&) {
    queue.data.clear();
    queue.items.clear();
    queue.shifts.clear();
    queue.incomplete = false;
}

fn reset_queue(index: i64) {
    if index == 0 { reset_queue(completions1); }
    else if index == 1 { reset_queue(completions2); }
    else if index == 2 { reset_queue(completions3); }
    else if index == 3 { reset_queue(completions4); }
    else { reset_queue(completions5); }
}

fn clear_completion_cache() {
    for i in completion_slots.len { reset_queue(i); }
    filter_version = -1;
    filter_cursor = -1;
    filter_text.clear();
    completion_count = 0;
}

fn cursor_shifts(queue: CompletionQueue&, cursor: i64, reset: bool) -> bool {
    var doc = document();
    doc.encoding = queue.encoding;
    let count = max(1, buffer.ranges.len);
    if !reset && queue.shifts.len != count { return false; }
    for i in count {
        let at = if i == buffer.primary { cursor } else { hx::cursor(buffer.text, buffer.ranges[i]) };
        let pos = lsp::pos_to_lsp_pos(doc, at);
        if reset {
            queue.shifts.push(lsp::CompletionShift { pos.line, pos.character, pos.character });
        } else {
            if pos.line != queue.shifts[i].line { return false; }
            queue.shifts[i].current = pos.character;
        }
    }
    true
}

fn cache_response(queue: CompletionQueue&, source: Response, cursor: i64) {
    queue.provider = source.provider;
    queue.incomplete = rpc::boolean(source.value, "isIncomplete");
    queue.encoding = buffer.encoding;
    for c in connections {
        if c.client.id == queue.provider && c.client.initialized { queue.encoding = c.client.encoding; break; }
    }
    let _ = cursor_shifts(queue, cursor, true);
    let list .= if rpc::array(source.value) { source.value } else { json::member(source.value, "items") };
    var item .= rpc::first(list);
    while item {
        let label = rpc::string(item, "label");
        if label.len > 0 {
            let name = retain_field(queue, label);
            let custom, has_filter = json::as_string(json::member(item, "filterText"));
            let filter = if has_filter { retain_field(queue, custom) } else { name };
            let key, ordered = json::as_string(json::member(item, "sortText"));
            let sort_key = if ordered { retain_field(queue, key) } else { name };
            let a = queue.data.len;
            rpc::value(queue.data, item);
            queue.items.push(CachedCompletion { name, filter, sort_key, rpc::integer(item, "kind"),
                                                rpc::boolean(item, "preselect"), CompletionSpan { a, queue.data.len } });
        }
        item .= item.next;
    }
}

fn cache_completions(sources: const Response[:], cursor: i64, auto: bool) {
    clear_completion_cache();
    filter_auto = auto;
    for source in sources {
        if completion_count >= completion_slots.len { break; }
        if !rpc::nonnull(source.value) { continue; }
        cache_response(completion_slots[completion_count].list, source, cursor);
        completion_count++;
    }
}

fn completion_offsets(provider: i64) -> const lsp::CompletionShift[:] {
    if filter_version == buffer.version {
        for i in completion_count {
            if completion_slots[i].list.provider == provider { return completion_slots[i].list.shifts[..]; }
        }
    }
    completions1.shifts[..0]
}

fn filter_active() -> bool {
    menu.version == filter_version && menu.items.len > 0 && menu.items[0].kind == ItemKind.Completion &&
    menu.items[0].row != 3
}

fn change_filter(cursor: i64) -> bool {
    if !filter_active() || cursor <= 0 || cursor > buffer.text.len || filter_version == buffer.version { return false; }
    let prefix = hx::fragment(buffer.text, completion::word_edit(buffer.text, cursor));
    if prefix.len == 0 || prefix == filter_text ||
        (!starts_with(prefix, filter_text) && !starts_with(filter_text, prefix)) { return false; }
    for i in completion_count {
        if !cursor_shifts(completion_slots[i].list, cursor, false) { return false; }
    }
    true
}
