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
    kind: i64, preselect: bool, style: i64, encoded: CompletionSpan,
    resolved: bool = false,
}

struct CompletionQueue {
    provider: i64 = 0, incomplete: bool = false,
    data: svc_pool::Span = svc_pool::Span {},
    items: svc_pool::Span = svc_pool::Span {},
    shifts: svc_pool::Span = svc_pool::Span {},
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
}

var completion_queues: CompletionQueue[>..] = [];
var completion_options_revision: i64 = 0;
var completion_data = slice_pool<u8> {};
var completion_items = slice_pool<CachedCompletion> {};
var completion_shifts = slice_pool<lsp::CompletionShift> {};
var filter_version: i64 = -1;
var filter_cursor: i64 = -1;
var filter_text: u8[>..] = [];
var filter_auto = false;

fn retain_field(data: u8[>..]&, text: const u8[:], base: i64) -> CompletionSpan {
    let a = data.len;
    data.append(text);
    CompletionSpan { base+a, base+data.len }
}

fn cache_option(data: u8[>..]&, item: json::Node?, label: const u8[:],
                base: i64 = 0, resolved: bool = false) -> CachedCompletion {
    let name = retain_field(data,label,base);
    let custom,has_filter = json::as_string(json::member(item,"filterText"));
    let filter = if has_filter { retain_field(data,custom,base) } else { name };
    let key,ordered = json::as_string(json::member(item,"sortText"));
    let sort_key = if ordered { retain_field(data,key,base) } else { name };
    let a = data.len;
    rpc::value(data,item);
    let kind = rpc::integer(item,"kind");
    CachedCompletion { name,filter,sort_key,kind,rpc::boolean(item,"preselect"),
                       lsp::completion_style(item,kind),CompletionSpan { base+a,base+data.len },resolved }
}

fn cached_field(queue: const CompletionQueue&, span: CompletionSpan) -> const u8[:] {
    svc_pool::view(completion_data, queue.data)[span.a..span.b]
}

// Enumerate the unfiltered set just once per provider update. The
// frontend measures labels even if the current filter hides them.
fn each_completion_option<F>() {
    for &queue in completion_queues {
        for item in svc_pool::view(completion_items, queue.items) {
            F(cached_field(queue,item.label),lsp::completion_kind(item.kind),item.style);
        }
    }
}

fn completion_payload(item: Item) -> const u8[:] {
    if item.completion_queue < 0 { return menu.data[item.a..item.b]; }
    if item.completion_queue >= completion_queues.len { return ""; }
    let queue .= completion_queues[item.completion_queue];
    if queue.provider != item.provider { return ""; }
    let options = svc_pool::view(completion_items,queue.items);
    if item.completion_option < 0 || item.completion_option >= options.len { return ""; }
    cached_field(queue,options[item.completion_option].encoded)
}

fn reset_queue(queue: CompletionQueue&) {
    svc_pool::release(completion_data, queue.data);
    svc_pool::release(completion_items, queue.items);
    svc_pool::release(completion_shifts, queue.shifts);
    queue.incomplete = false;
}

fn clear_completion_cache() {
    completion_options_revision += 1;
    for &queue in completion_queues { reset_queue(queue); }
    completion_queues.clear();
    filter_version = -1;
    filter_cursor = -1;
    filter_text.clear();
}

fn cursor_shifts(queue: CompletionQueue&, cursor: i64, reset: bool) -> bool {
    var doc = document();
    doc.encoding = queue.encoding;
    let count = max(1, buffer.ranges.len);
    if !reset && queue.shifts.len != count { return false; }
    if reset { svc_pool::resize(completion_shifts, queue.shifts, count); }
    let shifts = svc_pool::view(completion_shifts, queue.shifts);
    for i in count {
        let at = if i == buffer.primary { cursor } else { hx::cursor(buffer.text, buffer.ranges[i]) };
        let pos = lsp::pos_to_lsp_pos(doc, at);
        if reset {
            shifts[i] = lsp::CompletionShift { pos.line, pos.character, pos.character };
        } else {
            if pos.line != shifts[i].line { return false; }
            shifts[i].current = pos.character;
        }
    }
    true
}

fn cache_response(queue: CompletionQueue&, source: Response, cursor: i64) {
    completion_options_revision += 1;
    queue.provider = source.provider;
    queue.incomplete = rpc::boolean(source.value, "isIncomplete");
    queue.encoding = buffer.encoding;
    for c in connections {
        if c.client.id == queue.provider && c.client.initialized { queue.encoding = c.client.encoding; break; }
    }
    let _ = cursor_shifts(queue, cursor, true);
    let list .= if rpc::array(source.value) { source.value } else { json::member(source.value, "items") };
    var data: u8[>..] = [];
    var items: CachedCompletion[>..] = [];
    var item .= rpc::first(list);
    while item {
        let label = rpc::string(item, "label");
        if label.len > 0 { items.push(cache_option(data,item,label)); }
        item .= item.next;
    }
    svc_pool::replace(completion_data, queue.data, data);
    svc_pool::replace(completion_items, queue.items, items);
}

fn cache_completions(sources: const Response[:], cursor: i64, auto: bool) {
    clear_completion_cache();
    filter_auto = auto;
    for source in sources {
        if !rpc::nonnull(source.value) { continue; }
        completion_queues.push(CompletionQueue {});
        cache_response(completion_queues[completion_queues.len - 1], source, cursor);
    }
}

fn completion_offsets(provider: i64) -> const lsp::CompletionShift[:] {
    if filter_version == buffer.version {
        for queue in completion_queues {
            if queue.provider == provider { return svc_pool::view(completion_shifts, queue.shifts); }
        }
    }
    completion_shifts.items[..0]
}

fn filter_active() -> bool {
    menu.version == filter_version && menu.items.len > 0 && menu.items[0].kind == ItemKind.Completion &&
    menu.items[0].row != 3
}

fn change_filter(cursor: i64, waiting: bool = false) -> bool {
    if !filter_active() && !(waiting && menu.version == filter_version) { return false; }
    if cursor <= 0 || cursor > buffer.text.len || filter_version == buffer.version { return false; }
    let prefix = hx::fragment(buffer.text, completion::word_edit(buffer.text, cursor));
    if prefix.len == 0 || prefix == filter_text ||
        (!starts_with(prefix, filter_text) && !starts_with(filter_text, prefix)) { return false; }
    for &queue in completion_queues {
        if !cursor_shifts(queue, cursor, false) { return false; }
    }
    true
}
