// Imports provided by the second Wasm module in host/. All return values
// below zero are Linux errors. Slice lengths are in elements.
namespace unix;

extern fn hx_stack_limit() -> i64;

// The errors that the editor handles by themselves.
const ENOENT = -2;
const EINTR = -4;
const EIO = -5;
const EBADF = -9;
const EAGAIN = -11;
const ENOMEM = -12;
const EACCES = -13;
const EEXIST = -17;
const ENODEV = -19;
const ENOTDIR = -20;
const EISDIR = -21;
const EINVAL = -22;
const EFBIG = -27;
const EPIPE = -32;
const ENAMETOOLONG = -36;
const ELOOP = -40;
const EOPNOTSUPP = -95;
const ETIMEDOUT = -110;
const EINPROGRESS = -115;
const ESTALE = -116;

// The directory of a relative path.
const AT_FDCWD = -100;

// Flags of hx_open with their values on x86-64. The host translates them, and
// adds O_CLOEXEC.
const O_RDONLY = 0;
const O_WRONLY = 1;
const O_RDWR = 2;
const O_CREAT = 0x40;
const O_EXCL = 0x80;
const O_TRUNC = 0x200;
const O_APPEND = 0x400;
const O_NONBLOCK = 0x800;
const O_DIRECTORY = 0x10000;
const O_NOFOLLOW = 0x20000;
const O_PATH = 0x200000;

// Leave one page available for small temporary values in the same region.
fn document_limit() -> i64 { return max(0, hx_stack_limit()-65536); }

extern fn hx_close(fd: i64) -> i64;
extern fn hx_read(data: u8[:], fd: i64) -> i64;
extern fn hx_pread(data: u8[:], fd: i64, offset: i64) -> i64;
extern fn hx_write(data: const u8[:], fd: i64) -> i64;
// struct pollfd. The kernel fills in the upper half of events.
struct Watched { fd: i32, events: i32 = POLL_IN }
extern fn hx_poll_list(list: Watched[:], timeout: i64) -> i64;
extern fn hx_poll3(fd: i64, other: i64, worker: i64, events: i64, timeout: i64) -> i64;
extern fn hx_poll(fd: i64, other: i64, events: i64, timeout: i64) -> i64;

const POLL_IN: i32 = 1;
const POLL_OUT: i32 = 4;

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

// What can end the sleep of the editor: a file descriptor with something to
// read or write, or the time in milliseconds after which some work is due.
root struct Wakeups { list: Watched[>..] = [], timeout: i64 = 0 }

fn watch(w: Wakeups&, fd: i64, events: i32 = POLL_IN) { if fd >= 0 { w.list.push(Watched { fd: fd as i32, events: events }); } }
fn wake_within(w: Wakeups&, milliseconds: i64) { w.timeout = clamp(milliseconds, 0, w.timeout); }
fn sleep(w: Wakeups&) -> bool { hx_poll_list(w.list[..], w.timeout) >= 0 }
fn woken_by(w: const Wakeups&, index: i64) -> bool { w.list[index].events >> 16 != 0 }

fn write_all(fd: i64, data: const u8[:]) -> bool {
    var pos = 0;
    while pos < data.len {
        let n = hx_write(data[pos..], fd);
        if n <= 0 { return false; }
        pos += n;
    }
    true
}

fn cwd(out: u8[>..]&) -> bool {
    var buf: u8[4096] = [0;4096];
    let n = hx_getcwd(buf[..]);
    if n <= 0 { return false; }
    out.append(buf[..n-1]);
    true
}

extern fn hx_tcp_begin(address: const u8[:], port: i64, scope: i64) -> i64;
extern fn hx_tcp_status(fd: i64, timeout: i64) -> i64;
extern fn hx_free_port() -> i64;
