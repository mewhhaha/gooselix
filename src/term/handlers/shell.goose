// helix-term/src/commands/typed.rs::run_shell_command. Interactive :sh
// runs independently of the editor. Both pipes must be drained even when
// only stderr will be displayed. Wait for EOF and the child's exit.
namespace shell;
import os;
import slice_pool;
import stdx.pool;
import platform.linux;
import platform.process;
import term.commands.shell;
import view.editor;

struct Stream {
    start: i64 = 0,
    size: i64 = 0,
    capacity: i64 = 0,
    done: bool = false,
}
struct Job {
    handle: i64,
    status: i64 = 0,
    output: Stream = Stream {},
    errors: Stream = Stream {},
    // An opener tries the available desktop programs in order. Never
    // interpolate the URL into a shell command.
    url: Stream = Stream {},
    program: i64 = 0,
}

var jobs: Job[>..] = [];
var bytes = slice_pool<u8> {};

fn pending() -> bool { jobs.len > 0 }

fn watch(w: unix::Wakeups&) {
    for job in jobs {
        if job.handle <= 0 { continue; }
        let child = proc::children[job.handle-1];
        if !job.output.done { unix::watch(w, child.io); }
        if !job.errors.done { unix::watch(w, child.err); }
        if job.output.done && job.errors.done { unix::wake_within(w, 5); }
    }
}

fn start(e: const editor::Editor&, command: const u8[:], err: u8[>..]&) -> bool {
    var argv: u8[>..] = [];
    if !editor::shell_arguments(e, command, argv, err) { return false; }
    let h = proc::spawn(e.config.shell, argv, e.cwd, true, proc::Mode.Shell);
    if h <= 0 {
        var empty: u8[>..] = [];
        return editor::shell_output(h, "", "", empty, err);
    }
    jobs.push(Job { handle: h, .. });
    true
}

let OPENERS: const u8[:][4] = ["xdg-open", "gio", "gnome-open", "kde-open"];

fn try_opener(job: Job&) -> bool {
    var args: u8[>..] = [];
    while job.program < OPENERS.len {
        let program = OPENERS[job.program];
        job.program += 1;
        args.clear();
        if program == "gio" { args.append("open\0"); }
        args.append(content(job.url));
        let h = proc::spawn(program, args, "", true);
        if h <= 0 { continue; }
        let _ = unix::hx_eof(proc::children[h-1].io);
        job.handle = h;
        job.output.done = false;
        job.errors.done = false;
        return true;
    }
    false
}

fn open_external(url: const u8[:]) -> bool {
    if url.len == 0 || contains(url, 0) || !pooled::fits(bytes, url.len, unix::document_limit()) { return false; }
    let span = realloc_slice(bytes, bytes.items[..0], url.len);
    span.move_from(url);
    let at = bytes.items.range_index(span);
    let job .= jobs.push(Job {
        handle: 0, url: Stream { start: at, size: url.len, capacity: url.len, .. }, ..
    });
    if try_opener(job) { return true; }
    remove(jobs.len-1);
    false
}

fn pack(stream: Stream&, data: u8[>..]&) {
    let at = data.len;
    if stream.size > 0 { data.append(content(stream)); }
    stream.start = at;
    stream.capacity = stream.size;
}

// A final stderr packet can land behind a large stdout buffer while
// stdout is still draining. Reclaim spare capacity and put the growing
// stream last. Repacking changes offsets only after checking all sizes.
fn compact(last: Stream&, growth: i64, limit: i64) -> bool {
    var total = growth;
    for job in jobs {
        total += job.output.size + job.errors.size + job.url.size;
        if total > limit { return false; }
    }
    let skip = if last.capacity > 0 { last.start } else { -1 };
    var data: u8[>..] = [];
    for &job in jobs {
        if job.output.start != skip { pack(job.output, data); }
        if job.errors.start != skip { pack(job.errors, data); }
        if job.url.start != skip { pack(job.url, data); }
    }
    pack(last, data);
    recycle_all(bytes);
    if data.len > 0 { let _ = alloc_copy(bytes, data); }
    true
}

fn read(stream: Stream&, fd: i64, data: u8[>..]&, discard: bool, pipe: bool) -> i64 {
    if stream.done { return 0; }
    data.clear();
    let n = proc::drain(fd, data, 268435456, pipe);
    if n < 0 { stream.done = true; return 0; }
    if n == 0 || discard { return n; }
    if stream.size+n > stream.capacity {
        var capacity = max(stream.size+n, max(4096, 2*stream.capacity));
        let limit = unix::document_limit();
        if !pooled::fits(bytes, capacity, limit, stream.start, stream.capacity) {
            capacity = stream.size+n;
            if !pooled::fits(bytes, capacity, limit, stream.start, stream.capacity) &&
               !compact(stream, n, limit) { return unix::EFBIG; }
        }
        let start = stream.start;
        let span = realloc_slice(bytes, bytes.items[start..start+stream.capacity], capacity);
        stream.start = bytes.items.range_index(span);
        stream.capacity = capacity;
    }
    let offset = stream.start+stream.size;
    bytes.items[offset..offset+n].move_from(data[..]);
    stream.size += n;
    n
}

fn content(stream: Stream) -> const u8[:] {
    bytes.items[stream.start..stream.start+stream.size]
}

fn remove(i: i64) {
    for stream in [jobs[i].output, jobs[i].errors, jobs[i].url] {
        if stream.capacity > 0 {
            free_slice(bytes, bytes.items[stream.start..stream.start+stream.capacity]);
        }
    }
    if i+1 < jobs.len { jobs[i..jobs.len-1].move_from(jobs[i+1..]); }
    let _ = jobs.pop();
    if jobs.len == 0 { let _ = trim(bytes); }
}

fn stop() {
    while jobs.len > 0 {
        let i = jobs.len-1;
        let handle = jobs[i].handle;
        if jobs[i].url.size > 0 {
            // Tokio leaves a launched desktop opener running when its
            // callback is dropped. A quick :quit must not kill it before
            // it has had a chance to hand the URL to the desktop.
            if proc::alive(handle) {
                let pid = proc::children[handle-1].pid;
                proc::release(handle);
                let _ = unix::hx_wait(pid, 0);
            }
        } else { proc::cancel_group(handle); }
        remove(i);
    }
}

// Limit work per frame. A program writing to both streams cannot
// monopolize keyboard handling or another background job.
fn pump(job: Job&, data: u8[>..]&) {
    let child = proc::children[job.handle-1];
    for _ in 8 {
        let n = read(job.output, child.io, data, job.url.size > 0, child.pipes);
        let m = read(job.errors, child.err, data, job.url.size > 0, child.pipes);
        if n < 0 || m < 0 || job.output.size > 268435456 || job.errors.size > 16777216 {
            proc::cancel_group(job.handle);
            job.handle = 0;
            job.status = unix::EFBIG;
            return;
        }
        if n+m == 0 { break; }
    }
    if !job.output.done || !job.errors.done { return; }
    let status = unix::hx_wait(child.pid, unix::WAIT_SIGNAL);
    if status == unix::EAGAIN || status == unix::EINTR { return; }
    proc::release(job.handle);
    job.handle = 0;
    job.status = status;
}

// A successful desktop opener finishes silently. Only errors should
// interrupt the current status message.
enum Ready { Pending, Silent, Display }

fn check_job(job: Job&, data: u8[>..]&, output: u8[>..]&, err: u8[>..]&, display: bool) -> Ready {
    if job.handle > 0 { pump(job, data); }
    if job.handle > 0 { return Ready.Pending; }
    if job.url.size > 0 {
        if job.status == 0 { return Ready.Silent; }
        if try_opener(job) || !display { return Ready.Pending; }
        err.append("Opening URL in external program failed");
        return Ready.Display;
    }
    // Keep the result while a modal layer owns the title and input.
    if !display { return Ready.Pending; }
    let _ = editor::shell_output(job.status, content(job.output), content(job.errors), output, err);
    Ready.Display
}

fn poll(output: u8[>..]&, err: u8[>..]&, display: bool) -> bool {
    if !pending() { return false; }
    var data: u8[>..] = [];
    var i = 0;
    while i < jobs.len {
        let ready = check_job(jobs[i], data, output, err, display);
        if ready == Ready.Pending { i += 1; continue; }
        remove(i);
        if ready == Ready.Display { return true; }
    }
    false
}
