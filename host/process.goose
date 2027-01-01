// Unix process transport for git, formatters, language servers and shell
// commands. A separate stderr channel keeps protocol bytes unambiguous.
fn socket_pair(pair: u8[:]) -> i64 {
    return call(sys::SOCKETPAIR, 1, 0x80001, 0, host_address(pair)); // AF_UNIX, STREAM | CLOEXEC
}

fn pair_close(pair: u8[:]) {
    let _ = hx_close(host_load32(host_address(pair)));
    let _ = hx_close(host_load32(host_address(pair)+4));
}

// Leave the child's pipe ends blocking so commands can use ordinary stdio
// and reopen /dev/stdin and /dev/stdout. Only the editor multiplexes I/O.
fn channel(pair: u8[:], pipe: bool, input: bool = false) -> i64 {
    if !pipe { return socket_pair(pair); }
    let rc = call(sys::PIPE2,host_address(pair),0x80000); // O_CLOEXEC
    if rc < 0 { return rc; }
    let parent = host_load32(host_address(pair)+(if input { 4 } else { 0 }));
    let status = call(sys::FCNTL,parent,4,0x800); // F_SETFL O_NONBLOCK
    if status < 0 { pair_close(pair); }
    return status;
}

// Unlike send(MSG_NOSIGNAL), write to a pipe with a closed reader also
// sends SIGPIPE. Block it for this write and consume it on EPIPE before
// restoring the caller's signal mask. No change to child dispositions.
export fn hx_pipe_send(ptr: i64, len: i64, fd: i64) -> i64 {
    let data = span(ptr,len);
    var mask: u8[8] = [0;8];
    var old: u8[8] = [0;8];
    let bit = 1 << 12;
    let p = host_address(mask[..]);
    host_store64(p,bit);
    let status = call(sys::RT_SIGPROCMASK,0,p,host_address(old[..]),8);
    if status < 0 { return status; }
    let rc = call(sys::WRITE,fd,data,len);
    if (host_load64(host_address(old[..])) & bit) == 0 {
        if rc == -32 {
            var now: u8[16] = [0;16];
            let _ = call(sys::RT_SIGTIMEDWAIT,p,0,host_address(now[..]),8);
        }
        let _ = call(sys::RT_SIGPROCMASK,1,p,0,8);
    }
    return rc;
}

// Index NUL-terminated strings. Neither guest offsets nor native addresses
// cross the execve boundary except as the two arrays of checked strings.
fn index_strings(data: u8[:], out: u8[:]) -> bool {
    if data.len != 0 && data[data.len-1] != 0 { return false; }
    var n: i64 = 0;
    for b, i in data {
        if i == 0 || data[i-1] == 0 {
            if n + 16 > out.len { return false; }
            host_store64(host_address(out)+n, host_address(data)+i);
            n += 8;
        }
    }
    host_store64(host_address(out)+n, 0);
    return true;
}

fn environment(buf: u8[:]) -> i64 {
    let path: u8[19] = "/proc/self/environ\0";
    let fd = call(sys::OPENAT,-100,host_address(path[..]),0x80000);
    if fd < 0 { return fd; }
    var n: i64 = 0;
    while n < buf.len {
        let rc = call(sys::READ, fd, host_address(buf)+n, buf.len-n);
        if rc == 0 { break; }
        if rc < 0 { n = rc; break; }
        n += rc;
    }
    let _ = hx_close(fd);
    if n == buf.len { return -7; }
    return n;
}

// Put NUL-terminated assignments in place of the variables they name.
fn set_variables(env: u8[:], len: i64, changes: const u8[:]) -> i64 {
    var write = 0;
    var start = 0;
    for i in len {
        if env[i] != 0 { continue; }
        let end = i+1;
        if !assigned(env[start..end],changes) {
            for k in start..end { env[write] = env[k]; write++; }
        }
        start = end;
    }
    if write+changes.len >= env.len { return -7; }
    for c in changes { env[write] = c; write++; }
    return write;
}

fn assigned(variable: const u8[:], changes: const u8[:]) -> bool {
    var start = 0;
    while start < changes.len {
        var i = 0;
        while variable[i] == changes[start+i] && changes[start+i] != '=' && variable[i] != 0 { i++; }
        if variable[i] == '=' && changes[start+i] == '=' { return true; }
        while changes[start] != 0 { start++; }
        start++;
    }
    return false;
}

// Open /dev/null in a child, which stops if it can't.
fn null_device(access: i64, report: i64) -> i64 {
    let path: u8[10] = "/dev/null\0";
    let fd = call(sys::OPENAT,-100,host_address(path[..]),0x80000 | access);
    require_launch(fd,report);
    return fd;
}

fn child_exit(code: i64) { let _ = call(sys::EXIT,code); }

// Report a setup or execve error separately from the command's output.
// A successful execve closes the child's copy of the socket immediately.
fn require_launch(status: i64, report: i64) {
    if status >= 0 { return; }
    if report >= 0 {
        var message: u8[8] = [0;8];
        host_store64(host_address(message[..]),status);
        let _ = call(sys::SENDTO,report,host_address(message[..]),8,0x4000);
    }
    child_exit(if status == -2 { 127 } else { 126 });
}

fn launch_error(fd: i64, pid: i64) -> i64 {
    var message: u8[8] = [0;8];
    let rc = call(sys::RECVFROM,fd,host_address(message[..]),8,0x100); // MSG_WAITALL
    let _ = hx_close(fd);
    if rc == 0 { return 0; }
    if rc != 8 { let _ = call(sys::KILL,pid,9); }
    let _ = call(sys::WAIT4,pid,0,0);
    if rc == 8 { return host_load64(host_address(message[..])); }
    return if rc < 0 { rc } else { -5 };
}

export fn hx_spawn(ptr: i64, len: i64, dir: i64, size: i64, fds: i64, count: i64, flags: i64) -> i64 {
    if len <= 1 || len > 262144 || count != 3 { return -7; }
    let descriptors = span(fds,12);
    var cwd: u8[4096] = [0;4096];
    if size != 0 && !path_string(dir,size,cwd[..]) { return -22; }
    var command: u8[262144] = [0;262144];
    var argv: u8[65536] = [0;65536];
    host_copy(host_address(command[..]),span(ptr,len),len);
    // Assignments for the child end with an empty string.
    var first = 0;
    if (flags & 8) != 0 {
        while first < len && command[first] != 0 {
            while first < len && command[first] != 0 { first++; }
            first++;
        }
        first++;
    }
    if first >= len || command[first] == 0 || !index_strings(command[first..len],argv[..]) { return -22; }
    // The first indexed string is the executable path, then argv[0..].
    if host_load64(host_address(argv[..])+8) == 0 { return -22; }
    var env: u8[262144] = [0;262144];
    var envp: u8[65536] = [0;65536];
    var env_len = environment(env[..]);
    if env_len < 0 { return env_len; }
    if first > 1 { env_len = set_variables(env[..],env_len,command[..first-1]); }
    if env_len < 0 { return env_len; }
    if !index_strings(env[..env_len], envp[..]) { return -7; }

    let group = (flags & 1) != 0;
    let shell = (flags & 2) != 0;
    let filter = shell && (flags & 4) != 0;
    let detached = shell && (flags & 16) != 0;
    var io: u8[8] = [0;8];
    var err: u8[8] = [0;8];
    var input: u8[8] = [0;8];
    var launch: u8[8] = [0;8];
    let rc = channel(io[..],shell);
    if rc < 0 { return rc; }
    let rc2 = channel(err[..],shell);
    if rc2 < 0 { pair_close(io[..]); return rc2; }
    if shell {
        let rc3 = socket_pair(launch[..]);
        if rc3 < 0 { pair_close(io[..]); pair_close(err[..]); return rc3; }
    }
    if filter {
        let rc4 = channel(input[..],true,true);
        if rc4 < 0 {
            pair_close(launch[..]); pair_close(io[..]); pair_close(err[..]);
            return rc4;
        }
    }
    let report = if shell { host_load32(host_address(launch[..])+4) } else { -1 };
    let child = host_load32(host_address(io[..])+4);
    let errors = host_load32(host_address(err[..])+4);
    // SIGCHLD with no shared state is fork on both architectures.
    let pid = call(sys::CLONE,17);
    if pid < 0 {
        if filter { pair_close(input[..]); }
        if shell { pair_close(launch[..]); }
        pair_close(io[..]); pair_close(err[..]);
        return pid;
    }
    if pid == 0 {
        // A background shell has its own process group. Its descendants
        // can be cancelled together without signalling the terminal.
        if group { require_launch(call(sys::SETPGID,0,0),report); }
        // A clipboard program can stay behind to serve the selection. It must
        // outlive the terminal, and not hold the editor's pipes open.
        if detached { require_launch(call(sys::SETSID),report); }
        let _ = signal_mask(false);
        if size != 0 { require_launch(call(sys::CHDIR,host_address(cwd[..])),report); }
        var source = child;
        if filter { source = host_load32(host_address(input[..])); }
        else if shell { source = null_device(0,report); }
        var target = child;
        if detached && filter { target = null_device(1,report); }
        var messages = errors;
        if detached { messages = null_device(1,report); }
        require_launch(call(sys::DUP3,source,0),report);
        require_launch(call(sys::DUP3,target,1),report);
        require_launch(call(sys::DUP3,messages,2),report);
        require_launch(call(sys::EXECVE,host_address(command[..])+first,host_address(argv[..])+8,
                            host_address(envp[..])),report);
        return -1;
    }
    // Also set it in the parent to close the race with immediate shutdown.
    if group { let _ = call(sys::SETPGID,pid,pid); }
    if shell {
        let _ = hx_close(report);
        let error = launch_error(host_load32(host_address(launch[..])),pid);
        if error < 0 {
            if filter { pair_close(input[..]); }
            pair_close(io[..]); pair_close(err[..]);
            return error;
        }
    }
    let _ = hx_close(child);
    let _ = hx_close(errors);
    if filter { let _ = hx_close(host_load32(host_address(input[..]))); }
    host_store32(descriptors+8,if filter { host_load32(host_address(input[..])+4) } else { -1 });
    host_store32(descriptors,host_load32(host_address(io[..])));
    host_store32(descriptors+4,host_load32(host_address(err[..])));
    return pid;
}

export fn hx_send(ptr: i64, len: i64, fd: i64) -> i64 {
    return call(sys::SENDTO,fd,span(ptr,len),len,0x4040); // MSG_NOSIGNAL | DONTWAIT
}
export fn hx_receive(ptr: i64, len: i64, fd: i64) -> i64 {
    return call(sys::RECVFROM,fd,span(ptr,len),len,0x40);
}
export fn hx_eof(fd: i64) -> i64 { call(sys::SHUTDOWN,fd,1) }

// Bit 0 waits for completion. Bit 1 distinguishes a signal from an
// explicit exit(128 + signal) for commands which display the exit code.
export fn hx_wait(pid: i64, flags: i64) -> i64 {
    if pid <= 0 { return -22; }
    var result: u8[8] = [0;8];
    let p = host_address(result[..]);
    let rc = call(sys::WAIT4,pid,p,if (flags & 1) != 0 { 0 } else { 1 });
    if rc < 0 { return rc; }
    if rc == 0 { return -11; }
    let status = host_load32(p);
    if (status & 127) != 0 { return (if (flags & 2) != 0 { 256 } else { 128 }) + (status & 127); }
    return (status >> 8) & 255;
}

export fn hx_stop(pid: i64, force: i64) -> i64 {
    if pid <= 0 { return -22; }
    return call(sys::KILL,pid,if force != 0 { 9 } else { 15 });
}

export fn hx_stop_group(pid: i64, force: i64) -> i64 {
    if pid <= 1 { return -22; }
    return call(sys::KILL,-pid,if force != 0 { 9 } else { 15 });
}

// Debug adapters can use TCP instead of stdio. Bind only the loopback
// address when selecting a port for an adapter started by the editor.
export fn hx_free_port() -> i64 {
    let fd = call(sys::SOCKET,2,0x80001,0);
    if fd < 0 { return fd; }
    var addr: u8[16] = [2,0,0,0,127,0,0,1,0,0,0,0,0,0,0,0];
    var size: u8[4] = [16,0,0,0];
    let p = host_address(addr[..]);
    var rc = call(sys::BIND,fd,p,16);
    if rc == 0 { rc = call(sys::GETSOCKNAME,fd,p,host_address(size[..])); }
    let _ = hx_close(fd);
    if rc < 0 { return rc; }
    return ((addr[2] as i64) << 8) | addr[3];
}

// The guest supplies the parsed address in network byte order. Linux
// stores family and IPv6 scope ID in native order, port in network order.
export fn hx_tcp_begin(ptr: i64, len: i64, port: i64, scope: i64) -> i64 {
    if (len != 4 && len != 16) || port < 1 || port > 65535 ||
       scope < 0 || scope > 4294967295 || (len == 4 && scope != 0) { return -22; }
    let family = if len == 4 { 2 } else { 10 };
    var addr: u8[28] = [0;28];
    addr[0] = family as u8;
    addr[2] = (port >> 8) as u8;
    addr[3] = (port & 255) as u8;
    let at = host_address(addr[..]);
    host_copy(at + (if len == 4 { 4 } else { 8 }),span(ptr,len),len);
    host_store32(at+24,scope);
    let fd = call(sys::SOCKET,family,0x80801,0);
    if fd < 0 { return fd; }
    let rc = call(sys::CONNECT,fd,at,if len == 4 { 16 } else { 28 });
    if rc < 0 && rc != -115 { let _ = hx_close(fd); return rc; }
    return fd;
}

// A pending connection becomes writable on both success and failure.
// SO_ERROR reports which one occurred. The caller owns the descriptor
// until it closes the session, including on failure or cancellation.
export fn hx_tcp_status(fd: i64, timeout: i64) -> i64 {
    let ready = hx_poll(fd,-1,4,timeout);
    if ready == 0 || ready == -4 { return -115; }
    if ready < 0 { return ready; }
    var error: u8[4] = [0;4];
    var size: u8[4] = [4,0,0,0];
    let rc = call(sys::GETSOCKOPT,fd,1,4,host_address(error[..]),host_address(size[..]));
    if rc < 0 { return rc; }
    return -host_load32(host_address(error[..]));
}

// A disk writer needs a snapshot of the editor's bytes and no shared
// mutable state. A Linux fork keeps the snapshot copy-on-write. Only one
// small metadata packet or error travels back over the socket.
export fn hx_writer_start(fd: i64, count: i64) -> i64 {
    if count != 1 { return -22; }
    let out = span(fd,4);
    var pair: u8[8] = [0;8];
    let rc = call(sys::SOCKETPAIR,1,0x80005,0,host_address(pair[..])); // SEQPACKET | CLOEXEC
    if rc < 0 { return rc; }
    let reader = host_load32(host_address(pair[..]));
    let writer = host_load32(host_address(pair[..])+4);
    let pid = call(sys::CLONE,17);
    if pid < 0 { pair_close(pair[..]); return pid; }
    if pid == 0 {
        let _ = hx_close(reader);
        host_store32(out,writer);
    } else {
        let _ = hx_close(writer);
        host_store32(out,reader);
    }
    return pid;
}

// Child-only. A worker that starts commands leads their group, so that
// one signal ends all of them.
export fn hx_lead_group() -> i64 { call(sys::SETPGID,0,0) }

// Child-only cleanup. CLONE above gives each worker its own descriptor
// table. Keep its result socket and stdio, but release lock files, other
// worker endpoints, and language, syntax and debugger connections.
export fn hx_worker_isolate(keep: i64) -> i64 {
    if keep < 0 || keep > 0x7fffffff { return -22; }
    var first = 0;
    if keep > 3 { first = call(sys::CLOSE_RANGE,3,keep-1,0); }
    let rest = call(sys::CLOSE_RANGE,if keep < 3 { 3 } else { keep+1 },0xffffffff,0);
    return if first < 0 { first } else { rest };
}

// Reader children still use Goose list_dir and read_file via wtime.
// The launcher grants "/" before editor descriptors are allocated.
// Keep the grant by directory identity even when inherited descriptors
// have displaced it from fd 3. No host call exposes the grant table.
export fn hx_reader_isolate(keep: i64) -> i64 {
    if keep < 0 || keep > 0x7fffffff { return -22; }
    var slash: u8[2] = [47,0];
    var data: u8[256] = [0;256];
    let path = host_address(slash[..]);
    let at = host_address(data[..]);
    let rc = call(sys::STATX,-100,path,0,0x7ff,at);
    if rc < 0 { return rc; }
    let inode = host_load64(at+32);
    let device = host_load64(at+136);
    for fd in 3..keep {
        if call(sys::STATX,fd,path+1,0x1000,0x7ff,at) != 0 ||
           host_load64(at+32) != inode || host_load64(at+136) != device { continue; }
        if fd > 3 {
            let first = call(sys::CLOSE_RANGE,3,fd-1,0);
            if first < 0 { return first; }
        }
        if keep > fd+1 {
            let middle = call(sys::CLOSE_RANGE,fd+1,keep-1,0);
            if middle < 0 { return middle; }
        }
        return call(sys::CLOSE_RANGE,keep+1,0xffffffff,0);
    }
    return -9;
}

export fn hx_writer_exit(code: i64) { child_exit(code); }
