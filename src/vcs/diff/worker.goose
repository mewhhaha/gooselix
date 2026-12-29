// helix-vcs/src/diff/worker.rs. A cooperative mailbox keeps only the newest
// pending document and drains the last update on shutdown.
namespace vcs;

import vcs.diff;
import event.debounce;

let DIFF_DEBOUNCE_TIME_SYNC = 1;
let DIFF_DEBOUNCE_TIME_ASYNC = 96;

root struct DiffWorker {
    base: u8[>..] = [],
    offsets: i64[>..] = [],
    hunks: Hunk[>..] = [],
    generation: i64 = 0,
    valid: bool = false,
    ready: bool = false,
    pending: event::Debounce = event::Debounce {},
    blocking: bool = false,
}

fn reset(worker: DiffWorker&) {
    worker.base.clear();
    worker.offsets.clear();
    worker.hunks.clear();
    worker.ready = false;
    worker.valid = false;
    worker.blocking = false;
    event::dismiss(worker.pending);
}

fn update_diff_base(worker: DiffWorker&, base: const u8[:], now: i64) {
    reset(worker);
    worker.base.append(base);
    worker.ready = index_base(worker.base, worker.offsets);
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
    worker.valid = perform_diff(worker.base, worker.offsets, doc, worker.hunks);
    worker.generation++;
    true
}
