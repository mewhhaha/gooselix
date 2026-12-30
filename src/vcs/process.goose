// Process retirement shared by Git plumbing and CPU diff tasks. Canceling
// work never waits for a child on the interactive path.
namespace vcs;

import platform.linux;

var retiring: i64[>..] = [];

fn wait_child(pid: i64, blocking: bool) -> i64 {
    var code = unix::hx_wait(pid, if blocking { 1 } else { 0 });
    while code == -4 { code = unix::hx_wait(pid, if blocking { 1 } else { 0 }); }
    code
}

fn retire_child(pid: i64) {
    if pid > 0 && wait_child(pid, false) == -11 {
        let _ = unix::hx_stop(pid, 1);
        retiring.push(pid);
    }
}

fn reap_jobs(wait: bool = false) {
    var p = 0;
    for pid in retiring {
        if wait_child(pid, wait) == -11 {
            retiring[p] = pid;
            p++;
        }
    }
    retiring.pop_n(retiring.len - p);
}
