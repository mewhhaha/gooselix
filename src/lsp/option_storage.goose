// Completion list owners use stable offsets while the pending packet
// is copied across polls. Rewinding a packet releases any unpublished run.
namespace svc;

import lsp.storage;
import platform.linux;

struct CompletionSpan { a: i64, b: i64 }
struct CachedCompletion {
    label: CompletionSpan, filter: CompletionSpan, sort_key: CompletionSpan,
    kind: i64, preselect: bool, style: i64, encoded: CompletionSpan,
    resolved: bool = false, display: CompletionSpan = CompletionSpan { 0, 0 },
    score: i64 = -2, cells: i64 = -1,
}

var completion_data = slice_pool<u8> {};
var completion_rows = slice_pool<u8> {};
var completion_items = slice_pool<CachedCompletion> {};

struct PendingOptions {
    ticket: i64 = 0,
    data: svc_pool::Span = svc_pool::Span {},
    items: svc_pool::Span = svc_pool::Span {},
    rows: svc_pool::Span = svc_pool::Span {},
}

var staged_queue = PendingOptions {};

fn discard_options(ticket: i64) {
    if ticket <= 0 || staged_queue.ticket != ticket { return; }
    svc_pool::release(completion_data, staged_queue.data);
    svc_pool::release(completion_items, staged_queue.items);
    svc_pool::release(completion_rows, staged_queue.rows);
    staged_queue.ticket = 0;
}

// Prepare the final provider spans before dispatch. If an active menu
// still occupies too much space, retry normally when it has been released.
fn stage_options(ticket: i64, items: const CachedCompletion[:], data: const u8[:],
                 labels: const u8[:], deadline_ns: i64) -> bool {
    if staged_queue.ticket != ticket {
        discard_options(staged_queue.ticket);
        staged_queue.ticket = ticket;
    }
    let limit = unix::document_limit();
    let payload = svc_pool::copy_until(completion_data, staged_queue.data, data, 131072, limit, deadline_ns);
    if payload == svc_pool::Copy.Pending { return false; }
    if payload == svc_pool::Copy.NoSpace { discard_options(ticket); return true; }
    let entries = svc_pool::copy_until(completion_items, staged_queue.items, items, 1024, limit / 128, deadline_ns);
    if entries == svc_pool::Copy.Pending { return false; }
    if entries == svc_pool::Copy.NoSpace { discard_options(ticket); return true; }
    let rows = svc_pool::copy_until(completion_rows, staged_queue.rows, labels, 131072, limit, deadline_ns);
    if rows == svc_pool::Copy.Pending { return false; }
    if rows == svc_pool::Copy.NoSpace { svc_pool::release(completion_rows, staged_queue.rows); }
    true
}
