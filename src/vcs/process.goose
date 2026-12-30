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

fn retire_child(pid: i64, group: bool = false) {
    if pid <= 0 { return; }
    // A Git wrapper may have exited while its filter still holds the
    // output socket. Signal the private group before reaping its leader,
    // while the kernel cannot reuse that ID. Fork-only tasks run alone.
    let stopped = group && unix::hx_stop_group(pid,1) == 0;
    if wait_child(pid, false) == -11 {
        if !stopped { let _ = unix::hx_stop(pid, 1); }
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

// The socket is SOCK_SEQPACKET. Each successful send is one complete
// message. A closed parent socket or cancellation interrupts a full pipe.
fn send_packet(fd: i64, bytes: const u8[:]) -> bool {
    while true {
        let n = unix::hx_send(bytes, fd);
        if n == bytes.len { return true; }
        if n == -4 { continue; }
        if n != -11 { return false; }
        let ready = unix::hx_poll(fd, -1, 4, 100);
        if ready < 0 && ready != -4 { return false; }
    }
    false
}
