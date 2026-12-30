// helix-vcs/src/diff/worker.rs. Each open document owns its baseline,
// line index and latest published hunks. The cooperative mailbox retains
// only the newest pending revision, even while the document is unfocused.
namespace vcs;

import vcs.diff;
import event.debounce;
import slice_pool;

let DIFF_DEBOUNCE_TIME_SYNC = 1;
let DIFF_DEBOUNCE_TIME_ASYNC = 96;

// Pooled spans stay valid as other documents open, close or change size.
// reset() returns them to their pools when a baseline is replaced.
var blobs = slice_pool<u8> {};
var lines = slice_pool<i64> {};
var changes = slice_pool<Hunk> {};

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

struct DiffWorker {
    base: Span = Span {},
    offsets: Span = Span {},
    hunks: Span = Span {},
    generation: i64 = 0,
    valid: bool = false,
    ready: bool = false,
    pending: event::Debounce = event::Debounce {},
    blocking: bool = false,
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
    let next = pool_copy(blobs, encoding);
    release_cache(cache);
    cache.encoding = next;
    cache.trusted = allow;
    cache.ticket = ticket;
    cache.queued = now + 25;
}

fn set_branch(cache: Cache&, branch: const u8[:]) {
    pool_free(blobs, cache.branch);
    cache.branch = pool_copy(blobs, branch);
}

fn update_diff_base(worker: DiffWorker&, base: const u8[:], now: i64) {
    reset(worker);
    var offsets: i64[>..] = [];
    if !index_base(base, offsets) { return; }
    worker.base = pool_copy(blobs, base);
    worker.offsets = pool_copy(lines, offsets);
    worker.ready = true;
    event::schedule(worker.pending, now, 0);
}

fn update_document(worker: DiffWorker&, now: i64, synchronous: bool) {
    if !worker.ready { return; }
    worker.blocking = worker.blocking || synchronous;
    event::schedule(worker.pending, now, if worker.blocking {
        DIFF_DEBOUNCE_TIME_SYNC
    } else { DIFF_DEBOUNCE_TIME_ASYNC });
}

fn poll(worker: DiffWorker&, doc: const u8[:], now: i64, flush: bool = false) -> bool {
    if !worker.ready || worker.pending.deadline < 0 || (!flush && !event::due(worker.pending, now)) {
        return false;
    }
    event::dismiss(worker.pending);
    worker.blocking = false;
    var out: Hunk[>..] = [];
    worker.valid = perform_diff(bytes(worker.base), offsets(worker), doc, out);
    pool_free(changes, worker.hunks);
    worker.hunks = pool_copy(changes, out);
    worker.generation++;
    true
}
