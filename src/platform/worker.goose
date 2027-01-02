// Shared by forked editor tasks and Git subprocesses. Each caller
// owns its queue so shutting down one service can leave the others live.
namespace unix;

import platform.linux;

fn wait_child(pid: i64, blocking: bool) -> i64 {
    var code = hx_wait(pid, if blocking { 1 } else { 0 });
    while code == EINTR { code = hx_wait(pid, if blocking { 1 } else { 0 }); }
    code
}

fn retire_child(retiring: i64[>..]&, pid: i64, group: bool = false) {
    if pid <= 0 { return; }
    // A Git wrapper may have exited while its filter still holds the
    // output socket. Signal the private group before reaping its leader,
    // while the kernel cannot reuse that ID. Fork-only tasks run alone.
    let stopped = group && hx_stop_group(pid, 1) == 0;
    if wait_child(pid, false) == EAGAIN {
        if !stopped { let _ = hx_stop(pid, 1); }
        retiring.push(pid);
    }
}

fn reap_children(retiring: i64[>..]&, wait: bool = false) {
    var p = 0;
    for pid in retiring {
        if wait_child(pid, wait) == EAGAIN {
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
        let n = hx_send(bytes, fd);
        if n == bytes.len { return true; }
        if n == EINTR { continue; }
        if n != EAGAIN { return false; }
        let ready = hx_poll(fd, -1, 4, 100);
        if ready < 0 && ready != EINTR { return false; }
    }
    false
}
