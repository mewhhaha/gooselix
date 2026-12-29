// helix-event/src/debounce.rs. The caller supplies monotonic millisecond ticks,
// allowing both timeout and cancellation tests to run without sleeping.
namespace event;

struct Debounce { deadline: i64 = -1 }

fn schedule(d: Debounce&, now: i64, delay: i64) { d.deadline = now + delay; }
fn dismiss(d: Debounce&) { d.deadline = -1; }
fn due(d: Debounce&, now: i64) -> bool {
    if d.deadline < 0 || d.deadline > now { return false; }
    dismiss(d);
    true
}
