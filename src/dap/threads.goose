// helix-dap/src/client.rs::Client.thread_states. ThreadId is signed.
// Keys include the adapter slot because child adapters can reuse IDs.
namespace dap;

import dictionary;
import lsp.storage;
import platform.linux;

struct ThreadKey { adapter: i64, thread: i64 }
fn hash(k: ThreadKey) -> u64 { hash_mix((k.adapter as u64) ^ hash_mix(k.thread as! u64)) }

var thread_pool = slice_pool<i64> {};
var thread_reasons = dictionary<ThreadKey, i64> {};

// An allThreadsStopped event may describe thousands of threads with
// one long, adapter-defined reason. Share its text until the pending
// thread list and the last affected thread have both released it.
let RUNNING = -1;
let UNKNOWN = -2;
struct StopReason { bytes: svc_pool::Span, refs: i64 }
var reason_pool = slice_pool<StopReason> {};
var reason_bytes = slice_pool<u8> {};

fn stop_reason(text: const u8[:]) -> i64 {
    if text == "running" { return RUNNING; }
    var bytes = svc_pool::Span {};
    if !svc_pool::reserve(reason_bytes, bytes, text.len, unix::document_limit()) { return UNKNOWN; }
    svc_pool::replace(reason_bytes, bytes, text);
    let slot = alloc_slice(reason_pool, 1);
    slot[0] = StopReason { bytes: bytes, refs: 1 };
    reason_pool.items.range_index(slot)
}

fn release_reason(index: i64) {
    if index < 0 { return; }
    reason_pool.items[index].refs--;
    if reason_pool.items[index].refs == 0 {
        svc_pool::release(reason_bytes, reason_pool.items[index].bytes);
        free_slice(reason_pool, reason_pool.items[index..index+1]);
    }
}

fn lookup_thread(adapter: i64, thread: i64) -> const u8[:] {
    let index .= thread_reasons.get(ThreadKey { adapter, thread });
    guard index else { return "unknown"; }
    if index == RUNNING { return "running"; }
    if index == UNKNOWN { return "unknown"; }
    svc_pool::view(reason_bytes, reason_pool.items[index].bytes)
}

fn record_thread(adapter: i64, keys: svc_pool::Span&, thread: i64, reason: i64) {
    let key = ThreadKey { adapter, thread };
    let old .= thread_reasons.get(key);
    if old {
        if old == reason { return; }
        release_reason(old);
        old = reason;
    } else {
        if thread_reasons.count >= unix::document_limit()/128 { return; }
        let _ = thread_reasons.insert(key, reason);
        svc_pool::push(thread_pool, keys, thread);
    }
    if reason >= 0 { reason_pool.items[reason].refs++; }
}

fn reset_threads(adapter: i64, keys: svc_pool::Span&) {
    for thread in svc_pool::view(thread_pool, keys) {
        let key = ThreadKey { adapter, thread };
        let reason .= thread_reasons.get(key);
        if reason { release_reason(reason); }
        let _ = thread_reasons.remove(key);
    }
    svc_pool::release(thread_pool, keys);
}
