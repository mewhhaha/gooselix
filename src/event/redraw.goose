// helix-event/src/redraw.rs
namespace event;

struct Redraw { pending: bool = false, locks: i64 = 0 }

fn request_redraw(redraw: Redraw&) { redraw.pending = true; }
fn lock_frame(redraw: Redraw&) { redraw.locks++; }
fn unlock_frame(redraw: Redraw&) {
    assert(redraw.locks > 0);
    redraw.locks--;
}
fn start_frame(redraw: Redraw&) -> bool {
    if redraw.locks > 0 || !redraw.pending { return false; }
    redraw.pending = false;
    true
}
