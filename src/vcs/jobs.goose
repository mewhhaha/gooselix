// Run Git plumbing on the same nonblocking process transport as LSP. A
// replacement cancels an obsolete lookup without delaying the next redraw.
namespace vcs;

import vcs.git;
import vcs.tracked;
import vcs.partial;
import platform.linux;
import vcs.process;
import vcs.submodules;

enum Step {
    Idle, Head, Tree, Blob, Attributes, AutoCRLF,
    Root, Drivers, Status, WarnedIndex, SizedIndex, PartialStage, PartialWorktree,
    RawHead, EmptyTree, RawStage, RawWorktree, RawOthers,
    ModulePaths, ModuleOptions, ModuleFiles, ModuleDrivers, ModuleStatus, ModuleUntracked,
    MoveAttributes, IndexBlobs, Complete,
}
root struct GitJob {
    step: Step = Step.Idle,
    document: i64 = -1, ticket: i64 = 0,
    handle: i64 = 0, deadline: i64 = 0,
    cwd: u8[>..] = [], name: u8[>..] = [],
    output: u8[>..] = [], data: u8[>..] = [], branch: u8[>..] = [],
    oid: u8[..64] = [], relative: u8[>..] = [], attr: Attributes = Attributes {},
    trusted: bool = false, success: bool = false,
    queries: u8[>..] = [], written: i64 = 0,
    drivers: u8[>..] = [], removed: i64 = -1,
    warnings: u8[>..] = [], quotes: i64[>..] = [], tracked: u8[>..] = [],
    move_attrs: u8[>..] = [], modified_len: i64 = 0, moves: MoveConfig = MoveConfig {},
    modules: Submodules = Submodules {},
    is_status: bool = false, have_listing: bool = false,
}

fn release_job(job: GitJob&) {
    if proc::alive(job.handle) {
        let pid = proc::children[job.handle - 1].pid;
        proc::release(job.handle);
        retire_child(pid,true);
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
    job.drivers.clear();
    job.removed = -1;
    job.warnings.clear();
    job.quotes.clear();
    job.tracked.clear();
    job.move_attrs.clear();
    job.modified_len = 0;
    job.moves = MoveConfig {};
    job.modules.entries.clear();
    job.modules.names.clear();
    job.modules.cursor = -1;
    job.modules.first = 0;
    job.modules.failure = -1;
    job.is_status = false;
    job.have_listing = false;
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
    if step == Step.ModuleUntracked {
        // This name cannot exist in Linux procfs. Git only reads the
        // index for ls-files, leaving both the worktree and index alone.
        argv.append("GIT_INDEX_FILE=/proc/self/gooselix-empty-index\x00git\x00");
    }
    git_arguments(args, argv);
    job.output.clear();
    let command = if step == Step.ModuleUntracked { "/usr/bin/env" } else { "git" };
    job.handle = proc::spawn(command, argv, job.cwd, true);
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
    job.is_status = true;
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

// Keep the raw status in data throughout the optional steps. A failed
// auxiliary command must not hide an otherwise usable changed-files list.
fn optional_step(job: GitJob&, step: Step, args: const u8[:]) {
    next_step(job, step, args);
    if job.step == Step.Complete { job.success = true; }
}

fn query_blobs(job: GitJob&) {
    job.written = 0;
    if index_queries(job.data, job.queries) {
        optional_step(job, Step.IndexBlobs, INDEX_CONTENTS);
    } else {
        job.output.clear();
        finish_job(job, true);
    }
}

fn query_renames(job: GitJob&) {
    job.output.clear();
    job.written = 0;
    var modified: u8[>..] = [];
    if job.tracked.len == 0 { job.quotes.clear(); }
    modified_queries(job.data,job.warnings,job.quotes,modified);
    job.modified_len = modified.len;
    let _ = index_queries(job.data, job.queries, true, modified);
    tracked_queries(job.tracked,job.queries);
    if job.queries.len > 0 {
        optional_step(job, Step.MoveAttributes, MOVE_ATTRIBUTES);
    } else { query_blobs(job); }
}

fn after_listing(job: GitJob&) {
    if have_submodules(job.cwd) { optional_step(job, Step.ModulePaths, SUBMODULE_PATHS); return; }
    var args: u8[>..] = [];
    if module_blob(job.cwd,job.data,args) { optional_step(job, Step.ModulePaths, args); }
    else { after_modules(job); }
}

fn module_step(job: GitJob&, step: Step, command: const u8[:]) {
    var args: u8[>..] = [];
    module_directory(job.modules,args);
    args.append(command);
    optional_step(job,step,args);
}

fn query_module(job: GitJob&) {
    let checkout = select_module(job.modules, job.cwd);
    if checkout == Checkout.Missing { query_renames(job); return; }
    if checkout == Checkout.Plain {
        var args: u8[>..] = [];
        module_untracked(job.modules,args);
        optional_step(job,Step.ModuleUntracked,args);
        return;
    }
    var checkout: u8[>..] = [];
    path::join(job.cwd,module_path(job.modules),checkout);
    if have_submodules(checkout) { module_step(job,Step.ModulePaths,SUBMODULE_PATHS); }
    else { module_step(job,Step.ModuleDrivers,DRIVER_KEYS); }
}

fn after_modules(job: GitJob&) {
    if job.modules.cursor < 0 {
        let _ = module_status(job.modules, job.data, job.cwd);
        query_module(job);
    } else { module_step(job,Step.ModuleDrivers,DRIVER_KEYS); }
}

fn status_response(job: GitJob&, code: i64) {
    if job.step == Step.Root {
        job.cwd.clear();
        if code != 0 || job.output.len < 2 { finish_job(job, false); return; }
        if ends_with(job.output, "\n") { job.output.pop_n(1); }
        job.cwd.append(job.output);
        next_step(job, Step.Drivers, STATUS_CONFIG);
    } else if job.step == Step.Drivers {
        // git config --get-regexp returns one when there were no matches.
        if code != 0 && code != 1 { finish_job(job, false); return; }
        var args: u8[>..] = [];
        job.moves = move_config(job.output);
        if job.moves.invalid {
            job.output.clear();
            finish_job(job, true);
            return;
        }
        status_driver_keys(job.output, job.drivers);
        status_arguments(job.drivers, args);
        next_step(job, Step.Status, args);
    } else if job.step == Step.Status && code == 0 {
        job.data.append(job.output);
        job.have_listing = true;
        if warned_quotes(job.warnings,job.quotes) {
            optional_step(job, Step.WarnedIndex, "ls-files\x00--stage\x00-z");
        } else { after_listing(job); }
    } else if job.step == Step.Status && code == 128 && find(job.warnings,"working-tree-encoding") >= 0 {
        job.moves.tracked_failure = true;
        var args: u8[>..] = [];
        disable_drivers(job.drivers,args);
        args.append(STAGED_LIST);
        next_step(job,Step.PartialStage,args);
    } else if job.step == Step.Status && code == 128 &&
              (find(job.warnings,"ignore-submodules") >= 0 || find(job.warnings,"diff.") >= 0 ||
               find(job.warnings,"status.") >= 0) {
        job.moves.raw_status = true;
        next_step(job,Step.RawHead,"rev-parse\x00--verify\x00--quiet\x00HEAD");
    } else if job.step == Step.RawHead && code == 1 {
        // An unborn branch compares its index with the empty tree.
        // Ask Git for the object name without writing the object.
        next_step(job,Step.EmptyTree,"hash-object\x00-t\x00tree\x00--stdin");
    } else if job.step == Step.RawHead || job.step == Step.EmptyTree {
        if ends_with(job.output,"\n") { job.output.pop_n(1); }
        if code != 0 || !valid_oid(job.output) { finish_job(job,false); return; }
        var args: u8[>..] = [];
        disable_drivers(job.drivers,args);
        format(args,RAW_INDEX,"\x00",job.output,"\x00--");
        next_step(job,Step.RawStage,args);
    } else if job.step == Step.RawStage {
        if code != 0 || !raw_changes(job.output,job.data,true,job.cwd) { finish_job(job,false); return; }
        var args: u8[>..] = [];
        disable_drivers(job.drivers,args);
        args.append(RAW_WORKTREE);
        next_step(job,Step.RawWorktree,args);
    } else if job.step == Step.RawWorktree {
        if code != 0 || !raw_changes(job.output,job.data,false) { finish_job(job,false); return; }
        next_step(job,Step.RawOthers,RAW_OTHERS);
    } else if job.step == Step.RawOthers {
        if code != 0 || !raw_others(job.output,job.data) { finish_job(job,false); return; }
        job.have_listing = true;
        after_listing(job);
    } else if job.step == Step.PartialStage {
        if code != 0 || !raw_changes(job.output,job.data,true,job.cwd) { finish_job(job,false); return; }
        job.have_listing = true;
        var args: u8[>..] = [];
        disable_drivers(job.drivers,args);
        args.append(WORKTREE_LIST);
        optional_step(job,Step.PartialWorktree,args);
    } else if job.step == Step.PartialWorktree {
        // The known conversion failure also stops the worktree iterator.
        // Consume its complete records regardless of the exit status.
        after_listing(job);
    } else if job.step == Step.WarnedIndex {
        if code != 0 || job.output.len != 0 { job.tracked.clear(); }
        after_listing(job);
    } else if job.step == Step.ModulePaths {
        if code == 0 { module_config(job.modules, job.output, true); }
        if job.modules.entries.len == job.modules.first { after_modules(job); }
        else { module_step(job, Step.ModuleOptions, SUBMODULE_OPTIONS); }
    } else if job.step == Step.ModuleOptions {
        if code == 0 { module_config(job.modules, job.output, false); }
        var args: u8[>..] = [];
        module_directory(job.modules,args);
        if module_files(job.modules, args) { optional_step(job, Step.ModuleFiles, args); }
        else { after_modules(job); }
    } else if job.step == Step.ModuleFiles {
        if code == 0 { module_index(job.modules, job.output); }
        after_modules(job);
    } else if job.step == Step.ModuleUntracked {
        if code == 0 && job.output.len > 0 {
            if job.modules.entries[job.modules.cursor].parent < 0 {
                if !raw_others(job.output,job.data) { abort_job(job); return; }
            } else { module_changed(job.modules,job.data,unix::document_limit()); }
        }
        query_module(job);
    } else if job.step == Step.ModuleDrivers {
        if code != 0 && code != 1 { query_module(job); return; }
        var args: u8[>..] = [];
        module_directory(job.modules,args);
        disable_drivers(job.output, args);
        args.append("status\x00--porcelain=v2\x00-z\x00--no-renames\x00--ignore-submodules=dirty\x00");
        if job.modules.entries[job.modules.cursor].ignore == Ignore.Untracked { args.append("--untracked-files=no"); }
        else { args.append("--untracked-files=normal"); }
        optional_step(job, Step.ModuleStatus, args);
    } else if job.step == Step.ModuleStatus {
        if code == 0 && module_status(job.modules, job.output, job.cwd) {
            module_changed(job.modules, job.data, unix::document_limit());
        }
        query_module(job);
    } else if job.step == Step.MoveAttributes {
        var args: u8[>..] = [];
        if code == 0 {
            encoded_queries(job.queries[..job.modified_len], job.output, job.moves, job.move_attrs, args);
        }
        job.queries.clear();
        if args.len > 0 { optional_step(job,Step.SizedIndex,args); }
        else { query_blobs(job); }
    } else if job.step == Step.SizedIndex {
        if code == 0 { sized_entries(job.output,job.tracked); }
        query_blobs(job);
    } else if job.step == Step.IndexBlobs {
        if code != 0 { job.output.clear(); }
        finish_job(job, true);
    } else { finish_job(job, code == 0); }
}

fn abort_job(job: GitJob&) {
    // Preserve the status listing if only optional rename matching failed.
    let partial = job.have_listing;
    if partial { job.output.clear(); }
    finish_job(job, partial);
}

// A frame drains at most 1 MiB. Explicit change motions can elect to
// finish immediately by waiting for the current process's readable socket.
fn pump_job(job: GitJob&, wait: bool = false) -> bool {
    if job.step == Step.Idle { return false; }
    var budget = 32;
    while job.step != Step.Complete && (budget > 0 || wait) {
        let limit = if job.step == Step.IndexBlobs { 64 * 1024 * 1024 } else { 268435456 };
        if clock_ns() >= job.deadline || !proc::alive(job.handle) {
            abort_job(job);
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
        var n = 0;
        if job.step == Step.Status && child.err >= 0 {
            let _ = proc::drain(child.err,job.warnings,65536);
            n = proc::drain(child.io,job.output,limit);
        } else { n = proc::receive(job.handle, job.output, limit); }
        if n == -27 {
            abort_job(job);
            break;
        }
        if n > 0 {
            if job.step == Step.WarnedIndex {
                warned_entries(job.output,job.warnings,job.quotes,job.tracked);
            } else if job.step == Step.PartialWorktree && !partial_worktree(job.output,job.data,job.removed) {
                abort_job(job);
                break;
            }
            continue;
        }
        if n == 0 {
            if !wait { break; }
            let _ = unix::hx_poll(child.io, child.err, if job.written < job.queries.len { 5 } else { 1 }, 25);
            continue;
        }
        if job.step == Step.Status && child.err >= 0 && proc::drain(child.err,job.warnings,65536) > 0 { continue; }
        let code = unix::wait_child(child.pid, false);
        if code == -11 {
            if !wait { break; }
            sleep_ms(1);
            continue;
        }
        proc::release(job.handle);
        job.handle = 0;
        if job.is_status { status_response(job, code); }
        else { base_response(job, code); }
    }
    job.step == Step.Complete
}

// Synchronous callers use the same plumbing and optional transforms as
// the interactive picker, including the original snapshot's object IDs.
fn for_each_changed_file<F>(cwd: const u8[:], err: u8[>..]&) -> bool {
    var job = GitJob {};
    start_status(job, cwd);
    if !pump_job(job, true) || !job.success { cancel_job(job); return false; }
    let valid = merged_status(job.cwd, job.data, job.output, err, job.move_attrs, job.moves,
                              job.tracked, module_failure(job.modules)) { change => F(change) };
    cancel_job(job);
    valid
}
