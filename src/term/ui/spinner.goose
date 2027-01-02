// Port of helix-term/src/ui/spinner.rs. The event loop supplies elapsed
// milliseconds, keeping frame rendering deterministic and free of timers.
namespace tui;

fn spinner(elapsed_ms: i64, interval_ms: i64 = 80) -> const u8[:] {
    if elapsed_ms < 0 || interval_ms <= 0 { return " "; }
    let dots: const u8[:][8] = ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"];
    dots[(elapsed_ms / interval_ms) % dots.len]
}
