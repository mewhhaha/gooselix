// Shared child process support for jobs and the LSP/DAP transports.
// Callers pass NUL-separated arguments *without* argv[0]. Only explicit
// shell commands pass through a shell.
namespace proc;
import os;
import stdx.path;
import platform.linux;
import platform.socket;

// A source only writes its output and a sink only reads its input. Both may
// leave a process behind, in a session of its own.
enum Mode { Program, Shell, Filter, Source, Sink }

fn stream_flags(mode: Mode) -> i64 {
    if mode == Mode.Program { return 0; }
    if mode == Mode.Shell { return 2; }
    if mode == Mode.Filter { return 6; }
    if mode == Mode.Source { 18 } else { 22 }
}

const PIPE_SIZE = 65536;

// Ordinary protocol processes use one duplex socket plus stderr. Shell
// commands have independent output pipes. Only filters have a third pipe.
struct Child { pid: i64, io: i64, err: i64, input: i64 = -1, pipes: bool = false }
var children: Child[>..] = [];

// Use the same candidate order for discovery and execution. If a candidate
// has a missing script interpreter, execve can fail after access succeeds.
// A later entry can still start. Remember a permission failure for the case
// where no candidate starts.
fn search<F>(program: const u8[:], launch: bool) -> i64 {
    if program.len == 0 { return unix::ENOENT; }
    var direct = false;
    for ch in program {
        if ch == 0 { return unix::EINVAL; }
        if ch == '/' { direct = true; }
    }
    if direct {
        if !launch && unix::hx_access(program, 1) != 0 { return unix::ENOENT; }
        return F(program);
    }
    var path: u8[>..] = [];
    if !env("PATH", path) {
        path.append(if launch { "/bin:/usr/bin" } else { "/usr/local/bin:/usr/bin:/bin" });
    }
    var candidate: u8[>..] = [];
    var error = unix::ENOENT;
    var start = 0;
    for i in path.len+1 {
        if i < path.len && path[i] != ':' { continue; }
        candidate.clear();
        if start != i { candidate.append(path[start..i]); candidate.push('/'); }
        start = i+1;
        candidate.append(program);
        if candidate.len >= 4096 { continue; }
        var status = unix::hx_access(candidate, 1);
        if status == 0 && path::directory(candidate) { status = unix::EACCES; }
        if status == 0 {
            status = F(candidate[..]);
            if status > 0 || !launch { return status; }
        }
        if !launch { continue; }
        // Like posix_spawnp, skip missing components and stale mounts,
        // but surface errors such as ELOOP or ENOEXEC immediately.
        match status {
            unix::EACCES => { error = status; },
            unix::ENOENT, unix::ENOTDIR, unix::ESTALE, unix::ENODEV, unix::ETIMEDOUT => {},
            _ => { return status; },
        }
    }
    error
}

fn which(program: const u8[:], out: u8[>..]&) -> bool {
    let found = search(program, false) { path =>
        out.append(path);
        1
    };
    found == 1
}

fn spawn(program: const u8[:], arguments: const u8[:], cwd: const u8[:],
         group: bool = false, mode: Mode = Mode.Program, variables: const u8[:] = "") -> i64 {
    let flags = stream_flags(mode) | (if group { 1 } else { 0 }) | (if variables.len > 0 { 8 } else { 0 });
    let launched = search(program, mode != Mode.Program) { path =>
        spawn_at(path, program, arguments, cwd, flags, variables)
    };
    launched
}

fn spawn_at(path: const u8[:], program: const u8[:], arguments: const u8[:],
            cwd: const u8[:], flags: i64, variables: const u8[:] = "") -> i64 {
    var cmd: u8[>..] = [];
    // Each assignment ends in NUL, the list in another one.
    if variables.len > 0 { cmd.append(variables); cmd.push(0); }
    cmd.append(path);
    // execve receives the resolved filename separately from argv[0].
    // Scripts, shell diagnostics and programs with multiple names use
    // the spelling the editor supplied before the PATH lookup.
    cmd.push(0);
    cmd.append(program);
    cmd.push(0);
    if arguments.len > 0 {
        cmd.append(arguments);
        if arguments[arguments.len-1] != 0 { cmd.push(0); }
    }
    var fds: i32[3] = [-1, -1, -1];
    let pid = unix::hx_spawn(cmd, cwd, fds[..], flags);
    if pid <= 0 { return pid; }
    let child = Child { pid: pid, io: fds[0], err: fds[1], input: fds[2], pipes: (flags & 2) != 0 };
    track(child)
}

fn track(child: Child) -> i64 {
    for old, i in children {
        if old.pid == 0 { children[i] = child; return i+1; }
    }
    children.push(child);
    children.len
}

fn alive(handle: i64) -> bool {
    handle > 0 && handle <= children.len && children[handle-1].pid != 0
}

// At most one packet per call to keep the UI responsive to keystrokes.
// Zero means "try later", -1 is EOF, EFBIG an oversized response.
// Validate the next packet before extending the caller's sparse stack.
fn drain(fd: i64, out: u8[>..]&, limit: i64 = 268435456, pipe: bool = false) -> i64 {
    var buf: u8[32768] = [0;32768];
    let n = if pipe { unix::hx_read(buf[..], fd) } else { unix::hx_receive(buf[..], fd) };
    if n > 0 {
        if n > min(limit, unix::document_limit())-out.len { return unix::EFBIG; }
        out.append(buf[..n]);
        return n;
    }
    if n == unix::EAGAIN || n == unix::EINTR { 0 } else { -1 }
}

fn receive(handle: i64, out: u8[>..]&, limit: i64 = 268435456) -> i64 {
    if !alive(handle) { return -1; }
    let c = children[handle-1];
    var errors: u8[>..] = [];
    if c.err >= 0 { let _ = drain(c.err, errors); }
    drain(c.io, out, limit)
}

// A worker can watch its requester while a child stalls on a full pipe.
fn send(handle: i64, data: const u8[:], cancel_fd: i64 = -1, limit_ns: i64 = 5000000000) -> bool {
    if !alive(handle) { return false; }
    let c = children[handle-1];
    var pos = 0;
    var errors: u8[>..] = [];
    let until = clock_ns()+limit_ns;
    while pos < data.len {
        // A forked child has a packet socket, and reads no more than this.
        let n = unix::hx_send(data[pos..min(pos+32768, data.len)], c.io);
        if n > 0 { pos += n; continue; }
        if n != unix::EAGAIN || clock_ns() >= until { return false; }
        errors.clear();
        if c.err >= 0 { let _ = drain(c.err, errors); }
        let ready = unix::hx_poll(c.io, cancel_fd, 4, min(50, limit_ns/1000000));
        if cancel_fd >= 0 && ready > 0 && (ready & 2) != 0 { return false; }
    }
    true
}

fn close_input(handle: i64) {
    let c = children[handle-1];
    if c.input >= 0 {
        let _ = unix::hx_close(c.input);
        children[handle-1].input = -1;
    } else if !c.pipes { let _ = unix::hx_eof(c.io); }
}

fn release(handle: i64) {
    let c = children[handle-1];
    if c.input >= 0 { let _ = unix::hx_close(c.input); }
    let _ = unix::hx_close(c.io);
    if c.err >= 0 { let _ = unix::hx_close(c.err); }
    children[handle-1].pid = 0;
}

// Give all children the same termination grace period. Release each
// descriptor once even if two documents use the same transport.
fn close_many(handles: const i64[:]) {
    var pending: i64[>..] = [];
    for h in handles {
        if !alive(h) { continue; }
        let pid = children[h-1].pid;
        release(h);
        if pid <= 0 || unix::hx_wait(pid, 0) != unix::EAGAIN { continue; }
        let _ = unix::hx_stop(pid, 0);
        pending.push(pid);
    }
    for _ in 20 {
        var count = 0;
        for pid in pending {
            if unix::hx_wait(pid, 0) != unix::EAGAIN { continue; }
            pending[count] = pid;
            count += 1;
        }
        if count == 0 { return; }
        pending.pop_n(pending.len-count);
        sleep_ms(5);
    }
    for pid in pending { let _ = unix::hx_stop(pid, 1); }
    for pid in pending { let _ = unix::hx_wait(pid, 1); }
}

fn close(handle: i64) { close_many([handle]); }

fn cancel_group(h: i64) {
    if !alive(h) { return; }
    let pid = children[h-1].pid;
    let _ = unix::hx_stop_group(pid, 0);
    release(h);
    // Keep the leader unreaped until after the last group signal. Its
    // process ID cannot be reused for an unrelated process in between.
    sleep_ms(10);
    let _ = unix::hx_stop_group(pid, 1);
    let _ = unix::hx_wait(pid, 1);
}

// Multiplex writes, stdout and stderr. Waiting for all input to be consumed
// before reading output would deadlock on a filter larger than a pipe buffer.
fn run(program: const u8[:], arguments: const u8[:], cwd: const u8[:],
       input: const u8[:], out: u8[>..]&, errors: u8[>..]&,
       mode: Mode = Mode.Program) -> i64 {
    let h = spawn(program, arguments, cwd, false, mode);
    if h <= 0 { return h; }
    let c = children[h-1];
    var pos = 0;
    var eof = mode == Mode.Shell || mode == Mode.Source;
    var done = false;
    var err_done = false;
    let first = out.len;
    let error_first = errors.len;
    loop {
        if !eof {
            if pos < input.len {
                let n = if c.pipes { unix::hx_pipe_send(input[pos..], c.input) }
                        else { unix::hx_send(input[pos..], c.io) };
                if n > 0 { pos += n; }
                else if n != unix::EAGAIN {
                    // Rust fills the pipe before such a program can end.
                    if mode == Mode.Sink && input.len > PIPE_SIZE { release(h); return n; }
                    pos = input.len;
                }
            }
            if pos == input.len { close_input(h); eof = true; }
        }
        let stdout = if done { -1 } else { drain(c.io, out, 268435456, c.pipes) };
        let stderr = if err_done { -1 } else { drain(c.err, errors, 16777216, c.pipes) };
        if stdout == unix::EFBIG || stderr == unix::EFBIG {
            out.pop_n(out.len-first);
            errors.pop_n(errors.len-error_first);
            close(h);
            return unix::EFBIG;
        }
        done = stdout < 0;
        err_done = stderr < 0;
        // A filter can close its output early and still consume all input.
        if done && err_done && (eof || !c.pipes) { break; }
        let output = if done { -1 } else { c.io };
        let error = if err_done { -1 } else { c.err };
        let ready = if c.pipes { unix::hx_poll3(if eof { -1 } else { c.input }, output, error, 4, -1) }
                    else { unix::hx_poll(if eof { output } else { c.io }, error, if eof { 1 } else { 5 }, -1) };
        if ready < 0 { close(h); return ready; }
    }
    release(h);
    unix::hx_wait(c.pid, if mode == Mode.Program { 1 } else { 1 | unix::WAIT_SIGNAL })
}

fn run(program: const u8[:], arguments: const u8[:], cwd: const u8[:],
       input: const u8[:], out: u8[>..]&) -> i64 {
    var err: u8[>..] = [];
    run(program, arguments, cwd, input, out, err)
}

// A transport that keeps its own queue can make progress without blocking.
// Return zero for EAGAIN, a negative errno on failure or the bytes written.
fn try_send(handle: i64, data: const u8[:]) -> i64 {
    if !alive(handle) { return unix::EBADF; }
    let n = unix::hx_send(data, children[handle-1].io);
    if n == unix::EAGAIN { 0 } else { n }
}

fn free_port() -> i64 { unix::hx_free_port() }

fn tcp_begin(host: const u8[:], port: i64) -> i64 {
    var address: u8[..16] = [];
    let scope = net::address(host, address);
    if scope < 0 { return unix::EINVAL; }
    let fd = unix::hx_tcp_begin(address, port, scope);
    if fd < 0 { return fd; }
    track(Child { pid: -1, io: fd, err: -1, .. })
}

// Return zero when connected or -EINPROGRESS while waiting. After any
// other negative errno the owner must close the handle before retrying.
fn tcp_status(handle: i64) -> i64 {
    if !alive(handle) || children[handle-1].pid != -1 { return unix::EBADF; }
    unix::hx_tcp_status(children[handle-1].io, 0)
}

fn tcp(host: const u8[:], port: i64) -> i64 {
    let handle = tcp_begin(host, port);
    if handle < 0 { return handle; }
    let status = unix::hx_tcp_status(children[handle-1].io, 1500);
    if status == 0 { return handle; }
    close(handle);
    if status == unix::EINPROGRESS { unix::ETIMEDOUT } else { status }
}
