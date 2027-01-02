// Trusted Linux host for wtime-aot. Keep native addresses on this side of
// the ABI. Every guest slice is checked, including writable kernel buffers.
extern fn guest_check(offset: i64, size: i64);
extern fn guest_address(offset: i64) -> i64;
extern fn host_address(data: u8[:]) -> i64;
extern fn host_syscall(number: i64, a: i64, b: i64, c: i64, d: i64, e: i64, f: i64) -> i64;
extern fn host_copy(to: i64, from: i64, count: i64);
extern fn host_load32(address: i64) -> i64;
extern fn host_load64(address: i64) -> i64;
extern fn host_store32(address: i64, value: i64);
extern fn host_store64(address: i64, value: i64);

fn span(ptr: i64, len: i64) -> i64 {
    guest_check(ptr, len);
    return guest_address(ptr);
}

fn call(n: i64, a: i64 = 0, b: i64 = 0, c: i64 = 0, d: i64 = 0, e: i64 = 0, f: i64 = 0) -> i64 {
    loop {
        let rc = host_syscall(n, a, b, c, d, e, f);
        if rc != -4 { return rc; } // EINTR
    }
}

fn path_string(ptr: i64, len: i64, buf: u8[:]) -> bool {
    if len <= 0 || len >= buf.len { return false; }
    host_copy(host_address(buf), span(ptr, len), len);
    for b in buf[..len] { if b == 0 { return false; } }
    buf[len] = 0;
    return true;
}

export fn hx_close(fd: i64) -> i64 { host_syscall(sys::CLOSE, fd, 0, 0, 0, 0, 0) }
export fn hx_read(ptr: i64, len: i64, fd: i64) -> i64 { call(sys::READ, fd, span(ptr, len), len) }
export fn hx_pread(ptr: i64, len: i64, fd: i64, at: i64) -> i64 { call(sys::PREAD64, fd, span(ptr, len), len, at) }
export fn hx_write(ptr: i64, len: i64, fd: i64) -> i64 { call(sys::WRITE, fd, span(ptr, len), len) }

export fn hx_poll(fd: i64, other: i64, events: i64, timeout: i64) -> i64 {
    return hx_poll3(fd, other, -1, events, timeout);
}

// A third descriptor lets a worker wake a terminal already listening
// for input and signals. A negative descriptor disables this slot.
export fn hx_poll3(fd: i64, other: i64, worker: i64, events: i64, timeout: i64) -> i64 {
    var fds: u8[24] = [0;24];
    let p = host_address(fds[..]);
    host_store32(p, fd);
    host_store32(p+4, events & 0xffff);
    host_store32(p+8, other);
    host_store32(p+12, 1);
    host_store32(p+16, worker);
    host_store32(p+20, 1);
    var ts: u8[16] = [0;16];
    let t = host_address(ts[..]);
    host_store64(t, timeout / 1000);
    host_store64(t+8, timeout % 1000 * 1000000);
    let rc = call(sys::PPOLL, p, if worker < 0 { 2 } else { 3 }, if timeout < 0 { 0 } else { t }, 0, 8);
    if rc <= 0 { return rc; }
    return (if host_load32(p+4) >> 16 != 0 { 1 } else { 0 }) |
        (if host_load32(p+12) >> 16 != 0 { 2 } else { 0 }) |
        (if host_load32(p+20) >> 16 != 0 { 4 } else { 0 });
}

// The guest lays out its slice like struct pollfd of Linux.
export fn hx_poll_list(ptr: i64, count: i64, timeout: i64) -> i64 {
    var ts: u8[16] = [0;16];
    let t = host_address(ts[..]);
    host_store64(t, timeout / 1000);
    host_store64(t+8, timeout % 1000 * 1000000);
    return call(sys::PPOLL, span(ptr, count*8), count, if timeout < 0 { 0 } else { t }, 0, 8);
}

export fn hx_tty(ptr: i64, len: i64, fd: i64, op: i64) -> i64 {
    // TCGETS, TCSETS and TCSETSF use the Linux kernel termios (36 bytes).
    if op == 0x5413 { if len != 8 { return -22; } }
    else if (op != 0x5401 && op != 0x5402 && op != 0x5404) || len != 36 { return -22; }
    return call(sys::IOCTL, fd, op, span(ptr,len));
}

export fn hx_tty_open() -> i64 {
    let path: u8[9] = "/dev/tty\0";
    return call(sys::OPENAT, -100, host_address(path[..]), 0x80002);
}

// Read shutdown requests through a descriptor. This lets the main loop
// restore terminal state from ordinary Goose code before exiting.
fn signal_mask(on: bool) -> i64 {
    var bytes: u8[8] = [0;8];
    let p = host_address(bytes[..]);
    // HUP, INT, USR1 (reload), TERM, CONT, TSTP, WINCH on both Linux ABIs.
    host_store64(p, 1 | 2 | (1 << 9) | (1 << 14) | (1 << 17) | (1 << 19) | (1 << 27));
    let rc = call(sys::RT_SIGPROCMASK, if on { 0 } else { 1 }, p, 0, 8);
    if rc < 0 || !on { return rc; }
    return call(sys::SIGNALFD4, -1, p, 8, 0x80800);
}

export fn hx_signals(on: i64) -> i64 { signal_mask(on != 0) }
// SIGSTOP goes to the whole process group. A program that waits for the
// editor, such as git commit, would otherwise keep the terminal. If only the
// editor is continued, its stopped workers and that program follow.
export fn hx_suspend() -> i64 {
    let rc = call(sys::KILL, 0, 19);
    let _ = call(sys::KILL, 0, 18);
    return rc;
}
export fn hx_session_leader() -> i64 { if call(sys::GETSID, 0) == call(sys::GETPID) { 1 } else { 0 } }
// A worker may run out of stack, and its parent goes on without it. Saving
// its memory then takes minutes where a program collects the core dumps.
// The kernel gives such a program nothing under a limit of a single byte.
export fn hx_skip_core_dump() -> i64 {
    var limit: u8[16] = [0;16];
    let p = host_address(limit[..]);
    let rc = call(sys::PRLIMIT64, 0, 4, 0, p);
    if rc < 0 { return rc; }
    host_store64(p, 1);
    return call(sys::PRLIMIT64, 0, 4, p);
}
// sched_getaffinity returns the number of bytes written, rounded up
// to whole machine words. Fall back to a serial worker on older kernels.
export fn hx_affinity() -> i64 {
    var mask: u8[1024] = [0;1024];
    let rc = call(sys::SCHED_GETAFFINITY,0,mask.len,host_address(mask[..]));
    if rc <= 0 { return 1; }
    var n = 0;
    for byte in mask[..rc] {
        var bits = byte;
        while bits != 0 { n++; bits &= bits-1; }
    }
    return if n > 0 { n } else { 1 };
}

export fn hx_pid() -> i64 { call(sys::GETPID) }
export fn hx_euid() -> i64 { call(sys::GETEUID) }
export fn hx_getcwd(ptr: i64, len: i64) -> i64 { call(sys::GETCWD, span(ptr,len),len) }

export fn hx_mkdir(ptr: i64, len: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::MKDIRAT,-100,host_address(path[..]),0x1ff);
}

export fn hx_chdir(ptr: i64, len: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::CHDIR, host_address(path[..]));
}

fn move_path(ptr: i64, len: i64, target: i64, size: i64, flags: i64) -> i64 {
    var from: u8[4096] = [0;4096];
    var dest: u8[4096] = [0;4096];
    if !path_string(ptr,len,from[..]) || !path_string(target,size,dest[..]) { return -22; }
    return call(sys::RENAMEAT2,-100,host_address(from[..]),-100,host_address(dest[..]),flags);
}

// A preceding existence check cannot protect a destination created
// concurrently. RENAME_NOREPLACE makes that guarantee in the kernel.
export fn hx_rename_new(ptr: i64, len: i64, target: i64, size: i64) -> i64 {
    return move_path(ptr,len,target,size,1);
}

// A symlink can point to a relative path containing "..". Use the kernel
// for the entire write and cleanup so it resolves every component alike.
export fn hx_replace(ptr: i64, len: i64, target: i64, size: i64) -> i64 {
    return move_path(ptr,len,target,size,0);
}

export fn hx_unlink(ptr: i64, len: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::UNLINKAT,-100,host_address(path[..]),0);
}

// Directory traversal uses bare entry names relative to an open parent.
// In particular an entry reported as a directory can become a symlink
// before openat. Never follow it.
export fn hx_opendir_at(ptr: i64, len: i64, parent: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::OPENAT,parent,host_address(path[..]),sys::DIR_NOFOLLOW | 0x80000);
}

// Files of a repository are opened below a directory descriptor. A name
// that must not be a symlink fails with ELOOP. Never wait for a pipe.
export fn hx_open_at(ptr: i64, len: i64, parent: i64, follow: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::OPENAT,parent,host_address(path[..]),0x80800 | (if follow != 0 { 0 } else { sys::NOFOLLOW }));
}

// Refer to a directory without the permission to list it (O_PATH). Names
// below it cannot leave the tree that the caller descends into.
export fn hx_enter_at(ptr: i64, len: i64, parent: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::OPENAT,parent,host_address(path[..]),sys::DIR_NOFOLLOW | 0x280000);
}

export fn hx_getdents(ptr: i64, len: i64, fd: i64) -> i64 {
    return call(sys::GETDENTS64,fd,span(ptr,len),len);
}

export fn hx_unlink_at(ptr: i64, len: i64, parent: i64, directory: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::UNLINKAT,parent,host_address(path[..]),if directory != 0 { 512 } else { 0 });
}

export fn hx_stat(ptr: i64, len: i64, out: i64, size: i64, nofollow: i64) -> i64 {
    return hx_stat_at(ptr,len,out,size,-100,nofollow);
}

export fn hx_stat_at(ptr: i64, len: i64, out: i64, size: i64, fd: i64, nofollow: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if size != 256 || !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::STATX, fd, host_address(path[..]), nofollow & 256, 0x7ff, span(out,size));
}

export fn hx_fstat(fd: i64, out: i64, size: i64) -> i64 {
    if size != 256 { return -22; }
    var empty: u8[1] = [0];
    // STATX_BASIC_STATS with AT_EMPTY_PATH refers to the open file.
    return call(sys::STATX,fd,host_address(empty[..]),0x1000,0x7ff,span(out,size));
}

export fn hx_readlink(ptr: i64, len: i64, out: i64, size: i64) -> i64 {
    return hx_readlink_at(ptr,len,out,size,-100);
}

export fn hx_readlink_at(ptr: i64, len: i64, out: i64, size: i64, parent: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::READLINKAT,parent,host_address(path[..]),span(out,size),size);
}

export fn hx_access(ptr: i64, len: i64, mode: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    return call(sys::FACCESSAT,-100,host_address(path[..]),mode);
}

export fn hx_open(ptr: i64, len: i64, flags: i64, mode: i64) -> i64 {
    var path: u8[4096] = [0;4096];
    if !path_string(ptr,len,path[..]) { return -22; }
    let kind = (if flags & 0x10000 != 0 { sys::DIR_NOFOLLOW-sys::NOFOLLOW } else { 0 }) |
               (if flags & 0x20000 != 0 { sys::NOFOLLOW } else { 0 });
    return call(sys::OPENAT,-100,host_address(path[..]),(flags & ~0x30000) | kind | 0x80000,mode & 0x1ff);
}
export fn hx_lock(fd: i64, flags: i64) -> i64 { call(sys::FLOCK,fd,flags) }
export fn hx_fchmod(fd: i64, mode: i64) -> i64 { call(sys::FCHMOD,fd,mode & 0x1ff) }
export fn hx_fchgrp(fd: i64, gid: i64) -> i64 { call(sys::FCHOWN,fd,-1,gid) }
export fn hx_rewind(fd: i64) -> i64 { call(sys::LSEEK,fd,0,0) }
export fn hx_ftruncate(fd: i64, len: i64) -> i64 { call(sys::FTRUNCATE,fd,len) }
export fn hx_fsync(fd: i64) -> i64 { call(sys::FSYNC,fd) }
