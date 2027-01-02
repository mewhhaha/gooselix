// helix-stdx/src/cpu.rs. Keep capacity for rendering and Linux I/O.
namespace cpu;
import std;
import platform.linux;

var available = 0;

// Linux CPU quota from a cgroup-v2 cpu.max. "max" means unrestricted.
fn limit(count: i64, data: const u8[:]) -> i64 {
    let a, b, ok = split_once(trim(data), ' ');
    if !ok { return count; }
    let quota, q = parse_int(a);
    let period, p = parse_int(trim(b));
    if !q || !p || quota < 1 || period < 1 { return count; }
    return min(count, max(1, quota/period));
}

fn parallelism() -> i64 {
    if available > 0 { return available; }
    available = max(1, unix::hx_affinity());
    let fd = unix::hx_open("/sys/fs/cgroup/cpu.max", 0, 0);
    if fd >= 0 {
        var line: u8[128] = [0;128];
        let n = unix::hx_read(line[..], fd);
        let _ = unix::hx_close(fd);
        if n > 0 { available = limit(available, line[..n]); }
    }
    return available;
}

fn workers(count: i64) -> i64 { clamp((count-1)/2, 1, 4) }
fn auxiliary_workers(count: i64) -> i64 { clamp((count-1)/4, 1, 2) }
