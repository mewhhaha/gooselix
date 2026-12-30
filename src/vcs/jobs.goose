// Run Git plumbing on the same nonblocking process transport as LSP. A
// replacement cancels an obsolete lookup without delaying the next redraw.
namespace vcs;

import vcs.git;
import platform.linux;

enum Step { Idle, Head, Tree, Blob, Attributes, AutoCRLF, Root, Drivers, Status, IndexBlobs, Complete }
root struct GitJob {
    step: Step = Step.Idle,
    document: i64 = -1, ticket: i64 = 0,
    handle: i64 = 0, deadline: i64 = 0,
    cwd: u8[>..] = [], name: u8[>..] = [],
    output: u8[>..] = [], data: u8[>..] = [], branch: u8[>..] = [],
    oid: u8[..64] = [], relative: u8[>..] = [], attr: Attributes = Attributes {},
    trusted: bool = false, success: bool = false,
    queries: u8[>..] = [], written: i64 = 0,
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
    job.queries.clear();
    job.written = 0;
    job.trusted = false;
    job.success = false;
    job.oid.clear();
    job.relative.clear();
    job.attr = Attributes {};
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
    if job.queries.len == 0 { let _ = unix::hx_eof(proc::children[job.handle - 1].io); }
    job.step = step;
}

fn start_base(job: GitJob&, path: const u8[:], trusted: bool) {
    cancel_job(job);
    var file: u8[>..] = [];
    if !real_file(path, file) { return; }
    job.trusted = trusted && file == path;
    job.cwd.append(dirname(file));
    job.name.append(basename(file));
    job.deadline = clock_ns() + 10000000000;
    // Use this exact commit for ls-tree, even if HEAD changes during lookup.
    next_step(job, Step.Head, "rev-parse\x00HEAD\x00--symbolic-full-name\x00HEAD");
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
        if code == 0 { job.attr = attributes(job.output); }
        if job.trusted && job.attr.filter {
            format(args, "cat-file\x00--filters\x00--path=", job.relative, "\x00", job.oid);
        } else { format(args, "cat-file\x00blob\x00", job.oid); }
        next_step(job, Step.Blob, args);
        return;
    }
    if job.step == Step.AutoCRLF {
        var converted: u8[>..] = [];
        let ok = worktree(job.attr, job.output, job.oid, job.data, converted);
        job.data.clear();
        if ok { job.data.append(converted); }
        finish_job(job, ok);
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
        else { job.branch.append(branch_name(lines[1])); }
        format(args, "ls-tree\x00-z\x00--full-name\x00", lines[0], "\x00--\x00", job.name);
        next_step(job, Step.Tree, args);
    } else if job.step == Step.Tree {
        let tab = blob_tab(job.output);
        if tab < 0 || tab + 2 >= job.output.len || job.output[job.output.len - 1] != 0 {
            finish_job(job, false);
            return;
        }
        job.oid.append(job.output[12..tab]);
        job.relative.append(job.output[tab + 1..job.output.len - 1]);
        format(args, ATTRIBUTES, job.name);
        next_step(job, Step.Attributes, args);
    } else if job.step == Step.Blob {
        if job.trusted && job.attr.filter {
            job.data.append(job.output);
            finish_job(job, true);
        } else if job.attr.eol < 0 && find(job.output, "\n") >= 0 {
            job.data.append(job.output);
            next_step(job, Step.AutoCRLF, EOL_CONFIG);
        } else {
            let ok = worktree(job.attr, "", job.oid, job.output, job.data);
            finish_job(job, ok);
        }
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
    } else if job.step == Step.Status && code == 0 && index_queries(job.output, job.queries) {
        job.data.append(job.output);
        next_step(job, Step.IndexBlobs, index_contents(job.queries));
        if job.step == Step.Complete { job.success = true; }
    } else if job.step == Step.IndexBlobs {
        // Old Git versions without -Z still provide a complete porcelain
        // listing. Fall back to deletion/untracked rows when necessary.
        if code != 0 { job.output.clear(); }
        finish_job(job, true);
    } else { finish_job(job, code == 0); }
}

// A frame drains at most 1 MiB. Explicit change motions can elect to
// finish immediately by waiting for the current process's readable socket.
fn pump_job(job: GitJob&, wait: bool = false) -> bool {
    if job.step == Step.Idle { return false; }
    var budget = 32;
    while job.step != Step.Complete && (budget > 0 || wait) {
        let limit = if job.step == Step.IndexBlobs { 64 * 1024 * 1024 } else { 268435456 };
        if clock_ns() >= job.deadline || job.output.len > limit || !proc::alive(job.handle) {
            let partial = job.step == Step.IndexBlobs;
            if partial { job.output.clear(); }
            finish_job(job, partial);
            break;
        }
        budget--;
        let child = proc::children[job.handle - 1];
        if job.written < job.queries.len {
            let sent = proc::try_send(job.handle, job.queries[job.written..]);
            if sent < 0 { job.written = job.queries.len; }
            else { job.written += sent; }
            if job.written == job.queries.len { let _ = unix::hx_eof(child.io); }
        }
        let n = proc::receive(job.handle, job.output);
        if n > 0 { continue; }
        if n == 0 {
            if !wait { break; }
            let _ = unix::hx_poll(child.io, child.err, if job.written < job.queries.len { 5 } else { 1 }, 25);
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
        if job.step == Step.Root || job.step == Step.Drivers || job.step == Step.Status || job.step == Step.IndexBlobs {
            status_response(job, code);
        } else { base_response(job, code); }
    }
    job.step == Step.Complete
}
