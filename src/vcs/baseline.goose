// helix-vcs/src/git.rs::prepare_vcs: the branch of a file's repository
// and the content that a checkout of its committed version would have.
// The lookup runs in a forked child. Damaged repositories and slow filter
// commands can neither stop the editor nor hold up a frame.
namespace vcs;

import std;
import git.attributes;
import git.commit;
import git.config;
import git.files;
import git.filter;
import git.index;
import git.mapping;
import git.odb;
import git.refs;
import git.repository;
import git.tree;
import platform.linux;
import stdx.path;
import vcs.process;
import view.encoding;

let BASE_TIMEOUT = 10000000000;

root struct BaseJob {
    document: i64 = -1, ticket: i64 = 0,
    pid: i64 = -1, fd: i64 = -1, deadline: i64 = 0,
    named: bool = false, success: bool = false,
    branch: u8[>..] = [], data: u8[>..] = [],
}

// gix reads .gitattributes files that the worktree lacks from the index,
// or from the tree of HEAD in the linked worktree of a bare repository.
fn attribute_blobs(repo: git::Repo&, config: const git::Config&, tree: git::Id, file: const u8[:],
                   map: git::BlobMap&) -> bool {
    if repo.bare {
        var name: u8[>..] = [];
        var entry = git::TreeEntry {};
        for i in file.len+1 {
            if i > 0 && file[i-1] != '/' { continue; }
            name.clear();
            name.append(file[..i]);
            name.append(".gitattributes");
            let found = git::tree_entry(repo,tree,name,entry);
            if found == git::Lookup.Broken { return false; }
            if found == git::Lookup.Found && entry.mode & git::MODE_TYPE == git::MODE_FILE { git::add_blob(map,name,entry.id); }
        }
        return true;
    }
    var index = git::Index {};
    let status = git::read_index(repo,config,index);
    if status < 0 { return status == git::ENOENT; }
    let fold = git::config_flag(config,"core.ignoreCase",false);
    for e in index.entries {
        let name = git::entry_path(index,e);
        // An executable file does not count. Stage 2 is our side of a merge.
        if e.mode == 0x81a4 && git::entry_stage(e)%2 == 0 && git::same_name(path::basename(name),".gitattributes",fold) {
            git::add_blob(map,name,e.id);
        }
    }
    true
}

// Find the blob of a file in a tree and convert it like a checkout.
// Filter commands may come from the user's own configuration, or from
// that of a trusted repository, unless programs is false.
fn committed_file(repo: git::Repo&, config: const git::Config&, tree: git::Id, file: const u8[:],
                  programs: bool, out: u8[>..]&, error: u8[>..]&) -> git::Lookup {
    if !repo.has_work_dir || !path::in_tree(file,repo.work_dir) { return git::Lookup.Broken; }
    let name = path::relative(file,repo.work_dir);
    var entry = git::TreeEntry {};
    let found = git::tree_entry(repo,tree,name,entry);
    if found != git::Lookup.Found { return found; }
    var blob: u8[>..] = [];
    if git::entry_type(entry.mode) != git::MODE_FILE ||
       !git::is_object(git::read_object(repo,entry.id,blob)) { return git::Lookup.Broken; }
    var filters = git::Filters {};
    var attributes = git::AttributeStack {};
    var map = git::BlobMap {};
    if !attribute_blobs(repo,config,tree,name,map) ||
       !git::open_filters(filters,attributes,repo,config,programs,error) { return git::Lookup.Broken; }
    // gix reads no files of a worktree whose repository is bare.
    repo.has_work_dir = !repo.bare;
    let conversion,ok = git::conversion_at(filters,attributes,repo,map,name,error);
    if ok && git::to_worktree(filters,conversion,name,blob,out,error) { git::Lookup.Found } else { git::Lookup.Broken }
}

// Call F with the name of the branch if HEAD has a commit. The baseline
// can still be missing then. A path can lead through any number of links.
fn find_baseline<F>(file: const u8[:], trusted: bool, out: u8[>..]&) -> bool {
    var real: u8[>..] = [];
    if ends_with(file,"/") || !git::real_path(file,real) { return false; }
    var repo = git::Repo {};
    var config = git::Config {};
    // Trust in a workspace does not extend to what a link in it names.
    var target: u8[>..] = [];
    let allowed = trusted && path::resolve_target(file,target) && target[..] == file;
    if !git::discover(repo,config,path::parent(real),allowed) { return false; }
    var name: u8[>..] = [];
    var id = git::Id {};
    let head = git::head(repo,name,id);
    if head != git::Head.Branch && head != git::Head.Detached { return false; }
    var data: u8[>..] = [];
    let tree,ok = git::commit_tree(repo,id,data);
    if !ok { return false; }
    if head == git::Head.Detached {
        git::write_id(name,id,repo.id_size);
        name.pop_n(name.len-8);
        F(name[..]);
    } else { F(git::short_name(name)); }
    var ignored: u8[>..] = [];
    committed_file(repo,config,tree,real,true,out,ignored) == git::Lookup.Found
}

// Read a file at a commit for a review. A file that the commit does not
// have is empty. Reviews never start filter commands.
fn read_revision(file: const u8[:], commit: const u8[:], out: u8[>..]&, error: u8[>..]&) -> bool {
    var repo = git::Repo {};
    var config = git::Config {};
    if !git::discover(repo,config,path::parent(file),true) { return false; }
    var id,known = git::parse_id(commit,repo.id_size);
    var data: u8[>..] = [];
    let tree,ok = git::commit_tree(repo,id,data);
    known && ok && committed_file(repo,config,tree,file,false,out,error) != git::Lookup.Broken
}

// An existing document fixes the decoding of its Git baseline. A blob
// with malformed UTF-8 still has a visible diff, using the same maximal
// subpart replacement as the editor's decoding reader.
fn decode_base(data: const u8[:], preferred: const u8[:], out: u8[>..]&) -> bool {
    var name: u8[>..] = [];
    var bom = false;
    return encoding::decode(data,preferred,out,name,bom);
}

fn send_baseline(fd: i64, file: const u8[:], trusted: bool) -> bool {
    var data: u8[>..] = [];
    let ok = find_baseline(file,trusted,data) { name => if !unix::send_packet(fd,name) { return false; } };
    if !ok { return false; }
    var at = 0;
    while at < data.len {
        let end = min(at+32768,data.len);
        if !unix::send_packet(fd,data[at..end]) { return false; }
        at = end;
    }
    true
}

fn start_base(job: BaseJob&, file: const u8[:], trusted: bool) {
    cancel_base(job);
    var fd: i32[1] = [-1];
    let pid = unix::hx_writer_start(fd[..]);
    if pid < 0 { return; }
    if pid == 0 {
        let _ = unix::hx_lead_group();
        let _ = unix::hx_reader_isolate(fd[0]);
        let ok = send_baseline(fd[0],file,trusted);
        unix::hx_writer_exit(if ok { 0 } else { 1 });
        abort("baseline worker did not exit");
    }
    job.pid = pid;
    job.fd = fd[0];
    job.deadline = clock_ns()+BASE_TIMEOUT;
}

fn stop_base(job: BaseJob&) {
    if job.fd >= 0 { let _ = unix::hx_close(job.fd); }
    // Filter commands belong to the group of the worker.
    if job.pid > 0 { retire_child(job.pid,true); }
    job.fd = -1;
    job.pid = -1;
}

fn cancel_base(job: BaseJob&) {
    stop_base(job);
    job.document = -1;
    job.ticket = 0;
    job.named = false;
    job.success = false;
    job.branch.clear();
    job.data.clear();
    reap_jobs();
}

// Receive at most 256 KiB in one turn unless the caller waits for the
// result. Return whether the lookup has ended.
fn pump_base(job: BaseJob&, wait: bool = false) -> bool {
    if job.pid <= 0 { return true; }
    var packet: u8[32768] = [0;32768];
    var budget = 8;
    while wait || budget > 0 {
        budget--;
        if clock_ns() >= job.deadline { job.data.clear(); stop_base(job); return true; }
        let n = unix::hx_receive(packet[..],job.fd);
        if n == -4 { continue; }
        if n == -11 {
            if !wait { return false; }
            let _ = unix::hx_poll(job.fd,-1,1,25);
            continue;
        }
        if n > 0 && !job.named {
            job.branch.append(packet[..n]);
            job.named = true;
            continue;
        }
        if n > 0 && n <= unix::document_limit()-job.data.len { job.data.append(packet[..n]); continue; }
        if n == 0 {
            let code = unix::wait_child(job.pid,wait);
            if code == -11 { return false; }
            job.success = code == 0;
            job.pid = -1;
        }
        if !job.success { job.data.clear(); }
        stop_base(job);
        return true;
    }
    false
}
