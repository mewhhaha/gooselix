// Run Git plumbing on the same nonblocking process transport as LSP. A
// replacement cancels an obsolete lookup without delaying the next redraw.
namespace vcs;

import vcs.git;
import platform.linux;

enum Step { Idle, Head, Tree, Blob, Attributes, AutoCRLF, Root, Drivers, Status, Complete }
root struct GitJob {
    step: Step = Step.Idle,
    document: i64 = -1, ticket: i64 = 0,
    handle: i64 = 0, deadline: i64 = 0,
    cwd: u8[>..] = [], name: u8[>..] = [],
    output: u8[>..] = [], data: u8[>..] = [], branch: u8[>..] = [],
    trusted: bool = false, success: bool = false, crlf: bool = false,
}

var retiring: i64[>..] = [];

fn reap_jobs(wait: bool = false) {
    var p = 0;
    for pid in retiring {
        if unix::hx_wait(pid, if wait { 1 } else { 0 }) == -11 {
            retiring[p] = pid;
            p++;
        }
    }
    retiring.pop_n(retiring.len - p);
}

fn release_job(job: GitJob&) {
    if proc::alive(job.handle) {
        let pid = proc::children[job.handle - 1].pid;
        proc::release(job.handle);
        if unix::hx_wait(pid, 0) == -11 {
            let _ = unix::hx_stop(pid, 1);
            retiring.push(pid);
        }
    }
    job.handle = 0;
}

fn cancel_job(job: GitJob&) {
    release_job(job);
    job.step = Step.Idle;
    job.document = -1;
    job.ticket = 0;
    job.cwd.clear();
    job.name.clear();
    job.output.clear();
    job.data.clear();
    job.branch.clear();
    job.trusted = false;
    job.success = false;
    job.crlf = false;
    reap_jobs();
}

fn finish_job(job: GitJob&, ok: bool) {
    release_job(job);
    job.step = Step.Complete;
    job.success = ok;
}

fn next_step(job: GitJob&, step: Step, args: const u8[:]) {
    var argv: u8[>..] = [];
    git_arguments(args, argv);
    job.output.clear();
    job.handle = proc::spawn("git", argv, job.cwd);
    if job.handle <= 0 { finish_job(job, false); return; }
    let _ = unix::hx_eof(proc::children[job.handle - 1].io);
    job.step = step;
}

fn start_base(job: GitJob&, path: const u8[:], trusted: bool) {
    cancel_job(job);
    if path.len == 0 || ends_with(path, "/") || find(path, "\x00") >= 0 { return; }
    job.trusted = trusted;
    job.cwd.append(dirname(path));
    job.name.append(basename(path));
    job.deadline = clock_ns() + 10000000000;
    // Use this exact commit for ls-tree, even if HEAD changes during lookup.
    next_step(job, Step.Head, "rev-parse\x00HEAD\x00--abbrev-ref\x00HEAD");
}

fn start_status(job: GitJob&, cwd: const u8[:]) {
    cancel_job(job);
    job.cwd.append(cwd);
    job.deadline = clock_ns() + 30000000000;
    next_step(job, Step.Root, "rev-parse\x00--show-toplevel");
}

fn base_response(job: GitJob&, code: i64) {
    var args: u8[>..] = [];
    if job.step == Step.Attributes {
        let mode = if code == 0 { attr_crlf(job.output) } else { -1 };
        if mode < 0 { next_step(job, Step.AutoCRLF, "config\x00--get\x00core.autocrlf"); }
        else { job.crlf = mode == 1; finish_job(job, true); }
        return;
    }
    if job.step == Step.AutoCRLF {
        job.crlf = code == 0 && trim(job.output) == "true";
        finish_job(job, true);
        return;
    }
    if code != 0 { finish_job(job, false); return; }
    if job.step == Step.Head {
        let lines = split(job.output, '\n');
        if lines.len < 2 || (lines[0].len != 40 && lines[0].len != 64) || lines[1].len == 0 {
            finish_job(job, false);
            return;
        }
        if lines[1] == "HEAD" { job.branch.append(lines[0][..8]); }
        else { job.branch.append(lines[1]); }
        format(args, "ls-tree\x00-z\x00--full-name\x00", lines[0], "\x00--\x00", job.name);
        next_step(job, Step.Tree, args);
    } else if job.step == Step.Tree {
        let tab = blob_tab(job.output);
        if tab < 0 || tab + 2 >= job.output.len || job.output[job.output.len - 1] != 0 {
            finish_job(job, false);
            return;
        }
        let oid = job.output[12..tab];
        if job.trusted {
            let path = job.output[tab + 1..job.output.len - 1];
            format(args, "cat-file\x00--filters\x00--path=", path, "\x00", oid);
        } else { format(args, "cat-file\x00blob\x00", oid); }
        next_step(job, Step.Blob, args);
    } else if job.step == Step.Blob {
        job.data.append(job.output);
        if job.trusted || !convert_to_crlf(job.data) { finish_job(job, true); return; }
        format(args, "check-attr\x00-z\x00text\x00eol\x00--\x00", job.name);
        next_step(job, Step.Attributes, args);
    } else { finish_job(job, false); }
}

fn status_response(job: GitJob&, code: i64) {
    if job.step == Step.Root {
        job.cwd.clear();
        if code != 0 || job.output.len < 2 { finish_job(job, false); return; }
        if ends_with(job.output, "\n") { job.output.pop_n(1); }
        job.cwd.append(job.output);
        next_step(job, Step.Drivers, DRIVER_KEYS);
    } else if job.step == Step.Drivers {
        // git config --get-regexp returns one when there were no matches.
        if code != 0 && code != 1 { finish_job(job, false); return; }
        var args: u8[>..] = [];
        status_arguments(job.output, args);
        next_step(job, Step.Status, args);
    } else { finish_job(job, code == 0); }
}

// A frame drains at most 1 MiB. Explicit change motions can elect to
// finish immediately by waiting for the current process's readable socket.
fn pump_job(job: GitJob&, wait: bool = false) -> bool {
    if job.step == Step.Idle { return false; }
    var budget = 32;
    while job.step != Step.Complete && (budget > 0 || wait) {
        if clock_ns() >= job.deadline || job.output.len > 268435456 || !proc::alive(job.handle) {
            finish_job(job, false);
            break;
        }
        budget--;
        let child = proc::children[job.handle - 1];
        let n = proc::receive(job.handle, job.output);
        if n > 0 { continue; }
        if n == 0 {
            if !wait { break; }
            let _ = unix::hx_poll(child.io, child.err, 1, 25);
            continue;
        }
        let code = unix::hx_wait(child.pid, 0);
        if code == -11 {
            if !wait { break; }
            sleep_ms(1);
            continue;
        }
        proc::release(job.handle);
        job.handle = 0;
        if job.step == Step.Root || job.step == Step.Drivers || job.step == Step.Status {
            status_response(job, code);
        } else { base_response(job, code); }
    }
    job.step == Step.Complete
}
