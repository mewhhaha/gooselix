// Port of helix-core/src/increment/mod.rs.
namespace hx;
import core.increment.integer;
import core.increment.date_time;

fn increment(text: const u8[:], amount: i64, out: u8[>..]&) -> bool {
    let changed, _ = increment_bounded(text, amount, out, 0x7fffffffffffffff);
    return changed;
}

// Return whether the selection was recognized and whether its replacement
// fit. A failed capacity check leaves the destination unchanged.
fn increment_bounded(text: const u8[:], amount: i64, out: u8[>..]&, limit: i64) -> bool, bool {
    let start = out.len;
    let number, fits = increment::integer(text, amount, out, limit);
    if !fits { out.pop_n(out.len-start); return true, false; }
    if number { return true, true; }
    if limit-out.len >= 32 { return increment::date_time(text, amount, out), true; }
    var replacement: u8[>..] = [];
    if !increment::date_time(text, amount, replacement) { return false, true; }
    if replacement.len > limit-out.len { return true, false; }
    out.append(replacement);
    return true, true;
}
