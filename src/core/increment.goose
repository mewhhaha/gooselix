// Port of helix-core/src/increment/mod.rs.
namespace hx;
import core.increment.integer;
import core.increment.date_time;

fn increment(text: const u8[:], amount: i64, out: u8[>..]&) -> bool {
    return increment::integer(text,amount,out) || increment::date_time(text,amount,out);
}
