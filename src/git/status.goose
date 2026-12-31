// The status of a worktree like gix::Repository::status (gix 0.85) with the
// options Helix uses: HEAD against the index, the index against the files,
// untracked files and submodules. See LICENSE-gitoxide.
//
// A scan only reads. It can take long, so the editor runs it in a process
// of its own.
namespace git;

import std;
import platform.linux;
import stdx.path;
import git.attributes;
import git.changes;
import git.commit;
import git.config;
import git.dirwalk;
import git.driver;
import git.files;
import git.filter;
import git.gitmodules;
import git.hash;
import git.ignore;
import git.index;
import git.mapping;
import git.odb;
import git.refs;
import git.repository;
import git.rewrites;
import git.store;
import git.tree;
import git.worktree;

let RENAME_FAILURE = "Could not create diff-cache for similarity checks";
let TRACKER_FAILURE = "Failure during rename tracking";
let FULL_LIST = "The list of changes does not fit in memory";

// The state of a submodule.
enum Scanned { Clean, Dirty, Failed }

// A repository to scan. The first request is the one of the caller. All
// others are submodules, and only matter as a whole.
struct Request {
    git_dir: Span,
    work_dir: Span,
    // The commit in the index of the parent.
    id: Id = Id {},
    parent: i64 = -1,
    // The path of the submodule in the index of the parent.
    path: Span = Span {},
    // Only the commit counts.
    shallow: bool = false,
    untracked: bool = true,
    result: Scanned = Scanned.Clean,
}

root struct Requests {
    text: u8[>..] = [],
    list: Request[>..] = [],
    // Filter drivers run only in a workspace that the user trusts.
    programs: bool = false,
}

fn request_text(q: const Requests&, span: Span) -> const u8[:] { q.text[span.start..span.end] }

fn keep_text(q: Requests&, text: const u8[:]) -> Span {
    let start = q.text.len;
    q.text.append(text);
    Span { start:start, end:q.text.len }
}

// NTFS ignores spaces, dots and streams at the end of a name.
fn ends_ntfs_name(rest: const u8[:]) -> bool {
    for c in rest {
        if c == '\\' || c == ':' { return true; }
        if c != ' ' && c != '.' { return false; }
    }
    true
}

fn reserved_name(name: const u8[:], reserved: const u8[:]) -> bool {
    name.len >= reserved.len && same_name(name[..reserved.len],reserved) && ends_ntfs_name(name[reserved.len..])
}

// gix does not compare trees with names that could harm a checkout.
fn valid_tree_name(name: const u8[:], mode: i64) -> bool {
    if name.len == 0 || name == "." || name == ".." || index(name,'/') >= 0 { return false; }
    if reserved_name(name,".git") || reserved_name(name,"git~1") { return false; }
    if mode & MODE_TYPE != MODE_LINK { return true; }
    if reserved_name(name,".gitmodules") { return false; }
    for number in ["gitmod~1","gitmod~2","gitmod~3","gitmod~4"] { if reserved_name(name,number) { return false; } }
    true
}

// The commit of HEAD and its tree. Both stay null without a commit.
fn head_tree(repo: Repo&, id: Id&, tree: Id&) -> bool {
    var name: u8[>..] = [];
    id = Id {};
    tree = id;
    let state = head(repo,name,id);
    if state == Head.Unborn { return true; }
    if state == Head.Broken { return false; }
    var data: u8[>..] = [];
    let found,ok = commit_tree(repo,id,data);
    tree = found;
    ok
}

// Only the version of a file that is not in conflict can be staged.
fn stageable(e: IndexEntry) -> bool { entry_stage(e) == 0 && e.flags & ENTRY_INTENT_TO_ADD == 0 }

// Zero for a submodule, which never takes part in a rename.
fn rename_mode(mode: i64) -> i64 { if mode & MODE_TYPE == MODE_COMMIT { 0 } else { mode } }

fn add_staged(out: Changes&, index: const Index&, i: i64) -> bool {
    let e = index.entries[i];
    !stageable(e) || add_change(out,entry_path(index,e),Found.Added,rename_mode(e.mode),e.id)
}

fn tree_failure(tree: Id, size: i64, error: u8[>..]&) {
    error.clear();
    error.append("Could not create index from tree at ");
    write_id(error,tree,size);
}

// Add what the index has before a path of the tree. Then compare the entry
// with that path. i is the next entry of the index.
fn compare_staged(index: const Index&, i: i64&, file: const u8[:], mode: i64, id: Id, out: Changes&) -> bool {
    while i < index.entries.len {
        let e = index.entries[i];
        let order = compare(entry_path(index,e),file);
        if order > 0 { break; }
        i++;
        if order < 0 {
            if !add_staged(out,index,i-1) { return false; }
            continue;
        }
        if !stageable(e) || (e.id == id && e.mode == mode & 0xe1ed) { return true; }
        return add_change(out,file,Found.Modified);
    }
    add_change(out,file,Found.Deleted,rename_mode(mode),id)
}

fn empty_tree(size: i64) -> Id {
    let sha1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
    let sha256 = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321";
    let id,_ = parse_id(if size == 20 { sha1[..] } else { sha256[..] },size);
    id
}

// Compare the tree of HEAD with the index.
fn staged_changes(repo: Repo&, index: const Index&, tree: Id, out: Changes&, error: u8[>..]&) -> bool {
    if index.has_tree && index.tree == tree { return true; }
    if index.sparse { error.append("Cannot diff indices that contain sparse entries"); return false; }
    var i = 0;
    var room = true;
    var valid = true;
    let walked = null_id(tree) || tree == empty_tree(repo.id_size) || tree_walk(repo,tree) { file,mode,id =>
        valid = valid_tree_name(file_name(file),mode);
        if mode & MODE_TYPE != MODE_TREE { room = room && valid && compare_staged(index,i,file,mode,id,out); }
        if !room || !valid { Walk.Stop } else if mode & MODE_TYPE == MODE_TREE { Walk.Enter } else { Walk.Skip }
    };
    if !walked || !valid { clear_changes(out); tree_failure(tree,repo.id_size,error); return false; }
    while i < index.entries.len && room { room = add_staged(out,index,i); i++; }
    if !room { error.append(FULL_LIST); }
    room
}

// Keep the objects that can stand in for missing .gitattributes files and
// for .gitignore files outside a sparse checkout.
fn map_blobs(index: const Index&, attributes: BlobMap&, ignores: BlobMap&) {
    for e in index.entries {
        if e.mode & MODE_TYPE != MODE_FILE || (entry_stage(e) != 0 && entry_stage(e) != 2) { continue; }
        let file = entry_path(index,e);
        if ends_with(file,".gitattributes") && file_name(file) == ".gitattributes" { add_blob(attributes,file,e.id); }
        if e.flags & ENTRY_SKIP_WORKTREE != 0 && file_name(file) == ".gitignore" { add_blob(ignores,file,e.id); }
    }
}

// Compare the entries of the index with their files. Checked-out
// submodules become requests that follow after the scan.
fn tracked_changes(q: Requests&, k: i64, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&, map: const BlobMap&,
                   index: const Index&, modules: const Modules&, ignore: Ignore, out: Changes&) -> bool {
    var conflict = -1;
    for e,i in index.entries {
        if k > 0 && out.list.len > 0 { return true; }
        if e.flags & (ENTRY_ASSUME_VALID | ENTRY_SKIP_WORKTREE) != 0 { continue; }
        let file = entry_path(index,e);
        if entry_stage(e) != 0 {
            if conflict >= 0 && entry_path(index,index.entries[conflict]) == file { continue; }
            conflict = i;
            if !add_change(out,file,Found.Conflict) { w.error.append(FULL_LIST); return false; }
            continue;
        }
        let check = compare_entry(w,f,s,repo,map,file,e,index.mtime);
        if check == Check.Same { continue; }
        if check == Check.Failed { w.error.clear(); w.error.append(IO_FAILURE); return false; }
        if check == Check.Module {
            if !request_module(q,k,repo,modules,ignore,file,e.id) { module_failure(file,w.error); return false; }
            continue;
        }
        let kind = if check == Check.Removed { Found.Deleted } else if check == Check.Intent { Found.Untracked } else { Found.Modified };
        let mode = if check == Check.Removed { rename_mode(e.mode) } else { 0 };
        if !add_change(out,file,kind,mode,e.id) { w.error.append(FULL_LIST); return false; }
    }
    true
}

fn module_failure(file: const u8[:], error: u8[>..]&) {
    error.clear();
    format(error,"Could not determine status for submodule at '",file,"'");
}

fn is_file(name: const u8[:]) -> bool { path::metadata(name).mode & MODE_TYPE == MODE_FILE }

// The git directory of a submodule: .git, what it points to, or the place
// for the name in the parent.
fn module_git_dir(repo: Repo&, name: const u8[:], link: const u8[:], strict: bool, out: u8[>..]&) -> bool {
    if path::directory(link) { out.append(link); return true; }
    if is_file(link) {
        if follow_git_file(link,out) && path::directory(out) { return true; }
        if strict { return false; }
        out.clear();
    }
    format(out,repo.common_dir,"/modules/",name);
    true
}

// Queue a scan of a submodule if its state matters. Return false if gix
// cannot tell its state.
fn request_module(q: Requests&, k: i64, repo: Repo&, modules: const Modules&, global: Ignore,
                  file: const u8[:], id: Id) -> bool {
    let at = module_at(modules,file);
    if at < 0 { return true; }
    let name = module_name(modules,modules.list[at]);
    let ignore = if global == Ignore.Unset { modules.list[at].ignore } else { global };
    if ignore == Ignore.Invalid || !valid_module_name(name) { return false; }
    var work: u8[>..] = [];
    var link: u8[>..] = [];
    var git_dir: u8[>..] = [];
    path::join(repo.work_dir,file,work);
    path::join(work,".git",link);
    if !module_git_dir(repo,name,link,ignore != Ignore.All,git_dir) { return false; }
    // Without a checkout there is nothing to compare.
    if ignore == Ignore.All || !path::metadata(link).exists || !path::directory(git_dir) { return true; }
    var found: u8[>..] = [];
    if !git_dir_at(git_dir,found) { return true; }
    // A submodule can point back to a repository that contains it.
    var parent = k;
    while parent >= 0 {
        if request_text(q,q.list[parent].git_dir) == found { return false; }
        parent = q.list[parent].parent;
    }
    if q.list.len >= unix::document_limit()/1024 { return false; }
    q.list.push(Request {
        git_dir:keep_text(q,found), work_dir:keep_text(q,work), id:id, parent:k, path:keep_text(q,file),
        shallow:ignore == Ignore.Dirty, untracked:ignore != Ignore.Untracked, ..
    });
    true
}

// What a scan needs to know before it looks at the files. Return false if
// gix would fail there.
fn load_state(repo: Repo&, c: const Config&, index: Index&, tree: Id, modules: Modules&, blobs: BlobMap&,
              ignores: IgnoreStack&, skipped: BlobMap&) -> bool {
    if !load_modules(modules,repo,c,index,tree) || !open_ignores(ignores,c,repo.common_dir) { return false; }
    map_blobs(index,blobs,skipped);
    true
}

fn global_ignore(c: const Config&) -> Ignore {
    let value,_ = config_string(c,"diff.ignoreSubmodules");
    let ignore = parse_ignore(value);
    if ignore == Ignore.Invalid { Ignore.Unset } else { ignore }
}

fn untracked_scope(c: const Config&) -> Scope {
    let value,_ = config_string(c,"status.showUntrackedFiles");
    if value == "no" { return Scope.Nothing; }
    if value == "all" { Scope.AnyFile } else { Scope.AnyEntry }
}

// Scan one submodule. A single change makes it dirty.
fn scan_module(q: Requests&, k: i64) -> Scanned {
    var repo = Repo {};
    var c = Config {};
    var index = Index {};
    var modules = Modules {};
    var f = Filters {};
    var s = AttributeStack {};
    var ignores = IgnoreStack {};
    var blobs = BlobMap {};
    var skipped = BlobMap {};
    var w = Worktree {};
    var out = Changes {};
    var id = Id {};
    var tree = id;
    defer { close_drivers(f); leave_worktree(w); close_repo(repo); }
    var git_dir: u8[>..] = [];
    git_dir.append(request_text(q,q.list[k].git_dir));
    if !open_repo(repo,c,git_dir,owned_by_user(git_dir)) { return Scanned.Failed; }
    if !repo.has_work_dir {
        repo.work_dir.append(request_text(q,q.list[k].work_dir));
        repo.has_work_dir = true;
    }
    let found = head_tree(repo,id,tree);
    if id != q.list[k].id { return Scanned.Dirty; }
    if q.list[k].shallow { return Scanned.Clean; }
    let status = read_index(repo,c,index);
    if !found || (status < 0 && status != ENOENT) { return Scanned.Failed; }
    if !load_state(repo,c,index,tree,modules,blobs,ignores,skipped) { return Scanned.Failed; }
    if !open_filters(f,s,repo,c,q.programs,w.error) || !open_worktree(w,repo,check_options(c)) { return Scanned.Failed; }
    let staged = staged_changes(repo,index,tree,out,w.error);
    if out.list.len > 0 { return Scanned.Dirty; }
    let tracked = tracked_changes(q,k,w,f,s,repo,blobs,index,modules,global_ignore(c),out);
    if out.list.len > 0 { return Scanned.Dirty; }
    let scope = if q.list[k].untracked { untracked_scope(c) } else { Scope.Nothing };
    let walked = if scope == Scope.Nothing { Walked.Done } else { walk_untracked(w,repo,index,ignores,skipped,scope,out) };
    if walked == Walked.Found { return Scanned.Dirty; }
    if staged && tracked && walked == Walked.Done { Scanned.Clean } else { Scanned.Failed }
}

fn inside_dirty(q: const Requests&, k: i64) -> bool {
    var parent = q.list[k].parent;
    while parent > 0 {
        if q.list[parent].result == Scanned.Dirty { return true; }
        parent = q.list[parent].parent;
    }
    false
}

// Scan the submodules and the ones inside of them. A submodule is dirty if
// one of its own is.
fn scan_modules(q: Requests&) {
    var k = 1;
    while k < q.list.len {
        if !inside_dirty(q,k) {
            let result = scan_module(q,k);
            q.list[k].result = result;
        }
        k++;
    }
    while k > 1 {
        k--;
        let result = q.list[k].result;
        let parent = q.list[k].parent;
        if parent == 0 || result == Scanned.Clean { continue; }
        if result == Scanned.Dirty || q.list[parent].result == Scanned.Clean { q.list[parent].result = result; }
    }
}

// Add the dirty submodules to the changes. The first one without a state
// ends the list of tracked files, which is what gix reports by then.
fn add_modules(q: const Requests&, out: Changes&, tracked: i64, error: u8[>..]&) -> bool {
    for r,k in q.list {
        if k == 0 || r.parent != 0 { continue; }
        let file = request_text(q,r.path);
        if r.result == Scanned.Dirty && !add_change(out,file,Found.Modified) { error.append(FULL_LIST); return false; }
        if r.result != Scanned.Failed { continue; }
        for i in tracked {
            if compare(change_path(out,i),file) >= 0 { out.list[i].kind = Found.Consumed; out.list[i].mode = 0; }
        }
        module_failure(file,error);
        return false;
    }
    true
}

// Whether a file can be converted at all has to be known, even if its
// content does not matter.
fn can_fail(o: FilterOptions, v: Conversion) -> bool {
    v.codec != 0 || v.driver >= 0 || (o.safe == RoundTrip.Fail && v.lines != Lines.Binary)
}

fn deletes(c: const Changes&) -> bool {
    for change in c.list { if change.kind == Found.Deleted && change.mode != 0 { return true; } }
    false
}

// Give an untracked file the name its blob would get, for rename tracking.
// A file that is not readable gets none.
fn name_file(c: Changes&, i: i64, always: bool, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&,
             map: const BlobMap&) -> bool {
    var file: u8[>..] = [];
    file.append(change_path(c,i));
    let link = c.list[i].mode == MODE_LINK;
    var v = Conversion {};
    if !link {
        let found,ok = conversion_at(f,s,repo,map,file,w.error);
        if !ok { return false; }
        v = found;
    }
    if !always && (link || !can_fail(f.options,v)) { return true; }
    let parent = enter_directory(w,parent_dir(file));
    if parent < 0 { return true; }
    w.data.clear();
    if link {
        if !read_link(parent,file_name(file),w.data) { w.error.append("Could not read worktree link content"); return false; }
    } else if read_all(file_name(file),w.data,false,parent) < 0 { return true; }
    else if !raw(v) && !to_git(f,repo,v,file,Id {},w.data,w.error) { return false; }
    c.list[i].id = blob_id(w.data,repo.id_size);
    true
}

fn name_files(c: Changes&, first: i64, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&, map: const BlobMap&) -> bool {
    w.error.clear();
    let always = deletes(c);
    for i in first..c.list.len {
        if c.list[i].kind == Found.Untracked && c.list[i].mode != 0 && !name_file(c,i,always,w,f,s,repo,map) { return false; }
    }
    true
}

// Find the staged and the other changes of the repository around dir.
// Return false if gix would not even begin. Otherwise error is the reason
// why the changes are not complete, or empty.
fn scan_status(dir: const u8[:], trusted: bool, staged: Changes&, working: Changes&, error: u8[>..]&) -> bool {
    var q = Requests { programs:trusted, .. };
    var repo = Repo {};
    var c = Config {};
    var index = Index {};
    var modules = Modules {};
    var f = Filters {};
    var s = AttributeStack {};
    var ignores = IgnoreStack {};
    var blobs = BlobMap {};
    var skipped = BlobMap {};
    var w = Worktree {};
    var tracker = Tracker {};
    var id = Id {};
    var tree = id;
    defer { close_drivers(f); leave_worktree(w); close_repo(repo); }
    if !discover(repo,c,dir,trusted) || !repo.has_work_dir { return false; }
    let status = read_index(repo,c,index);
    if (status < 0 && status != ENOENT) || !head_tree(repo,id,tree) { return false; }
    if !load_state(repo,c,index,tree,modules,blobs,ignores,skipped) { return false; }
    if !open_filters(f,s,repo,c,trusted,w.error) {
        error.append(RENAME_FAILURE);
        return w.error != NO_ATTRIBUTES;
    }
    if !open_worktree(w,repo,check_options(c)) { return false; }
    tracker.options = diff_options(c);
    if staged_changes(repo,index,tree,staged,error) && !track_renames(tracker,staged,w,f,s,repo,blobs,c) {
        drop_tracked(staged);
        error.append(TRACKER_FAILURE);
    }

    q.list.push(Request { git_dir:keep_text(q,repo.git_dir), work_dir:keep_text(q,repo.work_dir), .. });
    let _ = tracked_changes(q,0,w,f,s,repo,blobs,index,modules,global_ignore(c),working);
    var reason: u8[>..] = [];
    reason.append(w.error);
    let tracked = working.list.len;
    let walked = walk_untracked(w,repo,index,ignores,skipped,Scope.All,working);
    if walked == Walked.Failed { reason.clear(); reason.append(w.error); }
    scan_modules(q);
    w.error.clear();
    if !add_modules(q,working,tracked,w.error) && walked != Walked.Failed { reason.clear(); reason.append(w.error); }
    tracker.worktree = true;
    if !name_files(working,tracked,w,f,s,repo,blobs) {
        clear_changes(working);
        reason.clear();
        reason.append(w.error);
    } else if !track_renames(tracker,working,w,f,s,repo,blobs,c) {
        drop_tracked(working);
        reason.clear();
        reason.append(TRACKER_FAILURE);
    }
    if error.len == 0 { error.append(reason); }
    true
}

// Without rename tracking gix keeps only what never took part in it.
fn drop_tracked(c: Changes&) {
    for &change in c.list {
        if change.kind != Found.Modified && change.kind != Found.Conflict && change.mode != 0 { change.kind = Found.Consumed; }
    }
}
