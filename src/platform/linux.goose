// Imports provided by the second Wasm module in host/. All return values
// below zero are Linux errors. Slice lengths are in elements.
namespace unix;

extern fn hx_stack_limit() -> i64;

// Leave one page available for small temporary values in the same region.
fn document_limit() -> i64 { return max(0, hx_stack_limit()-65536); }

extern fn hx_close(fd: i64) -> i64;
extern fn hx_read(data: u8[:], fd: i64) -> i64;
extern fn hx_pread(data: u8[:], fd: i64, offset: i64) -> i64;
extern fn hx_write(data: const u8[:], fd: i64) -> i64;
extern fn hx_poll3(fd: i64, other: i64, worker: i64, events: i64, timeout: i64) -> i64;
extern fn hx_poll(fd: i64, other: i64, events: i64, timeout: i64) -> i64;
extern fn hx_poll_all(fds: i64[:], timeout: i64) -> i64;

const POLL_IN: i64 = 1;
const POLL_OUT: i64 = 4;

// hx_poll_all ignores a negative descriptor.
fn poll_item(fd: i64, events: i64) -> i64 { (fd & 0xffffffff) | (events << 32) }
fn poll_hit(item: i64) -> bool { ((item >> 48) & 0xffff) != 0 }

extern fn hx_tty(data: u8[:], fd: i64, request: i64) -> i64;
extern fn hx_tty_open() -> i64;
extern fn hx_signals(on: i64) -> i64;
extern fn hx_skip_core_dump() -> i64;
extern fn hx_suspend() -> i64;
extern fn hx_session_leader() -> i64;
extern fn hx_affinity() -> i64;
extern fn hx_pid() -> i64;
extern fn hx_euid() -> i64;
extern fn hx_getcwd(data: u8[:]) -> i64;
extern fn hx_mkdir(path: const u8[:]) -> i64;
extern fn hx_chdir(path: const u8[:]) -> i64;
extern fn hx_rename_new(from: const u8[:], to: const u8[:]) -> i64;
extern fn hx_replace(from: const u8[:], to: const u8[:]) -> i64;
extern fn hx_unlink(path: const u8[:]) -> i64;
extern fn hx_opendir_at(path: const u8[:], parent: i64) -> i64;
extern fn hx_open_at(path: const u8[:], parent: i64, follow: i64) -> i64;
extern fn hx_enter_at(path: const u8[:], parent: i64) -> i64;
extern fn hx_getdents(data: u8[:], fd: i64) -> i64;
extern fn hx_unlink_at(path: const u8[:], parent: i64, directory: i64) -> i64;
extern fn hx_stat_at(path: const u8[:], data: u8[:], fd: i64, flags: i64) -> i64;
extern fn hx_stat(path: const u8[:], data: u8[:], flags: i64) -> i64;
extern fn hx_fstat(fd: i64, data: u8[:]) -> i64;
extern fn hx_readlink(path: const u8[:], data: u8[:]) -> i64;
extern fn hx_readlink_at(path: const u8[:], data: u8[:], parent: i64) -> i64;
extern fn hx_access(path: const u8[:], mode: i64) -> i64;
extern fn hx_open(path: const u8[:], flags: i64, mode: i64) -> i64;
extern fn hx_lock(fd: i64, flags: i64) -> i64;
extern fn hx_fchmod(fd: i64, mode: i64) -> i64;
extern fn hx_fchgrp(fd: i64, gid: i64) -> i64;
extern fn hx_rewind(fd: i64) -> i64;
extern fn hx_ftruncate(fd: i64, len: i64) -> i64;
extern fn hx_fsync(fd: i64) -> i64;
extern fn hx_writer_start(fd: i32[:]) -> i64;
extern fn hx_worker_isolate(keep: i64) -> i64;
extern fn hx_reader_isolate(keep: i64) -> i64;
extern fn hx_lead_group() -> i64;
extern fn hx_writer_exit(code: i64);
extern fn hx_spawn(command: const u8[:], dir: const u8[:], fds: i32[:], flags: i64) -> i64;
extern fn hx_pipe_send(data: const u8[:], fd: i64) -> i64;
extern fn hx_send(data: const u8[:], fd: i64) -> i64;
extern fn hx_receive(data: u8[:], fd: i64) -> i64;
extern fn hx_eof(fd: i64) -> i64;
// Preserve signals as 256+signum instead of 128+signum.
let WAIT_SIGNAL: i64 = 2;
extern fn hx_wait(pid: i64, flags: i64) -> i64;
extern fn hx_stop(pid: i64, force: i64) -> i64;
extern fn hx_stop_group(pid: i64, force: i64) -> i64;

fn write_all(fd: i64, data: const u8[:]) -> bool {
    var pos = 0;
    while pos < data.len {
        let n = hx_write(data[pos..], fd);
        if n <= 0 { return false; }
        pos += n;
    }
    return true;
}

fn cwd(out: u8[>..]&) -> bool {
    var buf: u8[4096] = [0;4096];
    let n = hx_getcwd(buf[..]);
    if n <= 0 { return false; }
    out.append(buf[..n-1]);
    return true;
}

extern fn hx_tcp_begin(address: const u8[:], port: i64, scope: i64) -> i64;
extern fn hx_tcp_status(fd: i64, timeout: i64) -> i64;
extern fn hx_free_port() -> i64;
