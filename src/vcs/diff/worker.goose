// helix-vcs/src/diff/worker.rs. Each open document owns its baseline,
// line index and latest published hunks. The cooperative mailbox retains
// only the newest pending revision, even while the document is unfocused.
namespace vcs;

import vcs.diff;
import vcs.diff.task;
import event.debounce;
import slice_pool;
import platform.linux;
import stdx.pool;

let DIFF_DEBOUNCE_TIME_SYNC = 1;
let DIFF_DEBOUNCE_TIME_ASYNC = 96;

// Pooled spans stay valid as other documents open, close or change size.
// reset() returns them to their pools when a baseline is replaced.
var blobs = slice_pool<u8> {};
var lines = slice_pool<i64> {};

struct Span { start: i64 = 0, end: i64 = 0 }

fn pool_copy<T>(pool: slice_pool<T>&, data: const T[:]) -> Span {
    if data.len == 0 { return Span {}; }
    let bytes = alloc_copy(pool, data);
    let at = pool.items.range_index(bytes);
    Span { at, at + data.len }
}

fn pool_free<T>(pool: slice_pool<T>&, span: Span) {
    if span.end > span.start { free_slice(pool, pool.items[span.start..span.end]); }
}

fn bytes(span: Span) -> const u8[:] { blobs.items[span.start..span.end] }

// A file that Helix does not compare has a baseline without any hunks. One
// that only this build has no room for has no diff at all.
struct DiffWorker {
    base: Span = Span {},
    offsets: Span = Span {},
    hunks: Span = Span {},
    generation: i64 = 0,
    valid: bool = false,
    ready: bool = false,
    oversized: bool = false,
    pending: event::Debounce = event::Debounce {},
    blocking: bool = false,
    task: DiffTask = DiffTask {},
}

struct Cache {
    diff: DiffWorker = DiffWorker {},
    branch: Span = Span {},
    encoding: Span = Span {},
    trusted: bool = false,
    ticket: i64 = 0, queued: i64 = -1,
}

fn offsets(worker: const DiffWorker&) -> const i64[:] { lines.items[worker.offsets.start..worker.offsets.end] }
fn hunks(worker: const DiffWorker&) -> const Hunk[:] { changes.items[worker.hunks.start..worker.hunks.end] }

fn reset(worker: DiffWorker&) {
    cancel_diff(worker.task);
    pool_free(blobs, worker.base);
    pool_free(lines, worker.offsets);
    pool_free(changes, worker.hunks);
    worker = DiffWorker { generation: worker.generation, .. };
}

fn release_cache(cache: Cache&) {
    reset(cache.diff);
    pool_free(blobs, cache.branch);
    pool_free(blobs, cache.encoding);
    cache = Cache {};
}

fn queue_cache(cache: Cache&, encoding: const u8[:], allow: bool, ticket: i64, now: i64) {
    // The supplied encoding can itself refer to the old cache.
    var name: u8[>..] = [];
    name.append(encoding);
    release_cache(cache);
    if !pooled::fits(blobs, name.len, unix::document_limit()) { return; }
    cache.encoding = pool_copy(blobs, name);
    cache.trusted = allow;
    cache.ticket = ticket;
    // The frame that shows the document comes first.
    cache.queued = now + 2;
}

fn set_branch(cache: Cache&, branch: const u8[:]) {
    pool_free(blobs, cache.branch);
    cache.branch = if pooled::fits(blobs, branch.len, unix::document_limit()) { pool_copy(blobs, branch) }
                   else { Span {} };
}

fn update_diff_base(worker: DiffWorker&, base: const u8[:], now: i64) {
    reset(worker);
    var offsets: i64[>..] = [];
    let limit = unix::document_limit();
    if !pooled::fits(blobs, base.len, limit) || !index_base(base, offsets) ||
       !pooled::fits(lines, offsets.len, limit / 8) { worker.valid = is_too_large(base); return; }
    worker.base = pool_copy(blobs, base);
    worker.offsets = pool_copy(lines, offsets);
    worker.ready = true;
    event::schedule(worker.pending, now, 0);
}

fn update_document(worker: DiffWorker&, now: i64, synchronous: bool) {
    if !worker.ready { return; }
    cancel_diff(worker.task);
    worker.blocking = worker.blocking || synchronous;
    event::schedule(worker.pending, now, if worker.blocking {
        DIFF_DEBOUNCE_TIME_SYNC
    } else { DIFF_DEBOUNCE_TIME_ASYNC });
}

fn suspend_diff(worker: DiffWorker&, now: i64) {
    if worker.task.pid <= 0 { return; }
    cancel_diff(worker.task);
    event::schedule(worker.pending, now, 0);
}

// Whether the next poll starts a comparison and needs the document.
fn needs_document(worker: const DiffWorker&, now: i64, flush: bool) -> bool {
    worker.ready && worker.pending.deadline >= 0 && (flush || worker.pending.deadline <= now)
}

fn poll(worker: DiffWorker&, doc: const u8[:], now: i64, flush: bool = false, background: bool = false) -> bool {
    if worker.task.pid > 0 {
        if !collect_diff(worker.task, flush) { return false; }
        pool_free(changes, worker.hunks);
        let task = worker.task;
        worker.valid = task.count >= 0 || worker.oversized;
        worker.hunks = if task.count > 0 { Span { task.at, task.at + task.count } } else { Span {} };
        worker.task = DiffTask {};
        worker.generation++;
        return true;
    }
    if !needs_document(worker, now, flush) { return false; }
    // Keep quick comparisons in the editor. A long document or many short
    // lines can make interning and hunk computation span multiple frames.
    let large = doc.len + bytes(worker.base).len >= 256 * 1024 || offsets(worker).len >= 8192;
    let spawn = background && large && !flush;
    if spawn && running_diffs >= MAX_DIFF_TASKS { return false; }
    event::dismiss(worker.pending);
    worker.blocking = false;
    worker.oversized = is_too_large(doc);
    if spawn && submit_diff(worker.task, bytes(worker.base), offsets(worker), doc) { return false; }
    var out: Hunk[>..] = [];
    let compared = perform_diff(bytes(worker.base), offsets(worker), doc, out) &&
                   pooled::fits(changes, out.len, unix::document_limit() / 32);
    pool_free(changes, worker.hunks);
    worker.valid = compared || worker.oversized;
    worker.hunks = if compared { pool_copy(changes, out) } else { Span {} };
    worker.generation++;
    true
}
