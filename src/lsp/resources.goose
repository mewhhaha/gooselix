// helix-view/src/handlers/lsp.rs::apply_document_resource_op.
// Resolve each URI at its place in documentChanges. Inspect original
// entries and planned creations without changing disk during validation.
namespace svc;

import lsp.connections;
import stdx.remove;
import platform.linux;

var preparing_resource: i64 = -1;

// Files are mutated by the editor only after all operations are validated.
// Later text edits use the new URI but still target the old document until
// the rename has been applied.
fn file_name(uri: const u8[:], out: u8[>..]&, allow_directory: bool = false) -> bool {
    var raw: u8[>..] = [];
    if !lsp::decode_uri(uri, raw) || !starts_with(raw, "/") ||
       (!allow_directory && ends_with(raw, "/")) { return false; }
    for component in split(raw,'/') { if component.len > 255 { return false; } }
    path::canonicalize(raw, out) && out != "/"
}

fn file_edit(file: const u8[:], creation: i64) -> i64 {
    for e, i in result.files {
        if e.creation == creation && result.paths[e.path_a..e.path_b] == file { return i; }
    }
    -1
}

fn remap_name(file: u8[>..]&, from: const u8[:], to: const u8[:]) -> bool {
    if to.len + file.len - from.len >= 4096 { return false; }
    var name: u8[>..] = [];
    name.append(to);
    name.append(file[from.len..]);
    file.clear();
    file.append(name);
    true
}

// Walk backward to distinguish the file originally at a path from another
// created at the same name after a move. A moved-away URI stays unavailable
// until it is explicitly reused. Directory prefixes end at path boundaries.
fn resource_at(name: const u8[:], until: i64, file: u8[>..]&) -> ResourceState {
    file.clear();
    file.append(name);
    for n in until {
        let step = result.operations[until-1-n];
        if step.kind == Operation.Rename {
            let r = result.renames[step.index];
            let source = result.paths[r.old_a..r.old_b];
            let target = result.paths[r.new_a..r.new_b];
            if path::in_tree(file,target,r.directory) {
                if !remap_name(file,target,source) { return ResourceState { removed:true, .. }; }
            } else if path::in_tree(file,source,r.directory) { return ResourceState { removed:true, .. }; }
        } else {
            let create = step.kind == Operation.Create;
            let r = if create { result.creates[step.index] } else { result.deletes[step.index] };
            let target = result.paths[r.path_a..r.path_b];
            if !path::in_tree(file,target,r.directory) { continue; }
            if !create || file != target { return ResourceState { removed:true, .. }; }
            let mode = if r.directory { 0x4000 } else { 0x8000 };
            return ResourceState { meta:path::Metadata { exists:true, mode:mode, .. }, creation:step.index, .. };
        }
    }
    ResourceState { meta:path::metadata(file,false), .. }
}

fn resource_directory(state: ResourceState, original: const u8[:]) -> bool {
    let kind = state.meta.mode & 0xf000;
    kind == 0x4000 || (kind == 0xa000 && path::directory(original))
}

// Open buffers retain their identities across moves and remain available
// on deletion. Check each destination in its own coordinate system.
fn planned_name(name: const u8[:], start: i64, until: i64, file: u8[>..]&, check: bool = false) -> bool {
    file.clear();
    file.append(name);
    for i in start..until {
        let step = result.operations[i];
        if step.kind == Operation.Rename {
            let r = result.renames[step.index];
            let source = result.paths[r.old_a..r.old_b];
            let target = result.paths[r.new_a..r.new_b];
            if check && path::in_tree(file,target,r.directory) { return false; }
            if path::in_tree(file,source,r.directory) && !remap_name(file,source,target) { return false; }
        } else if check && step.kind == Operation.Create {
            let r = result.creates[step.index];
            if file == result.paths[r.path_a..r.path_b] { return false; }
        }
    }
    true
}

fn unshadowed(name: const u8[:], start: i64 = 0) -> bool {
    if name.len == 0 || start >= result.operations.len { return true; }
    var current: u8[>..] = [];
    planned_name(name,start,result.operations.len,current,true)
}

fn destination_open(name: const u8[:], directory: bool) -> bool {
    var current: u8[>..] = [];
    for doc in documents {
        if doc.version < 0 || doc.scratch >= 0 { continue; }
        if !planned_name(stored(doc.file),0,result.operations.len,current) ||
           path::in_tree(current,name,directory) { return true; }
    }
    for file in result.files {
        let start = if file.creation >= 0 { result.creates[file.creation].step+1 } else { 0 };
        if !planned_name(result.paths[file.path_a..file.path_b],start,result.operations.len,current) ||
           path::in_tree(current,name,directory) { return true; }
    }
    false
}

fn planned_empty(name: const u8[:], original: const u8[:], state: ResourceState, until: i64) -> bool {
    // An earlier creation or a move into this directory can add a child
    // that did not exist in the original directory listing.
    for i in until {
        let step = result.operations[i];
        if step.kind == Operation.Delete { continue; }
        var introduced: u8[>..] = [];
        if step.kind == Operation.Create {
            let r = result.creates[step.index];
            introduced.append(result.paths[r.path_a..r.path_b]);
        } else {
            let r = result.renames[step.index];
            introduced.append(result.paths[r.new_a..r.new_b]);
        }
        var child: u8[>..] = [];
        if !planned_name(introduced,i+1,until,child) { return false; }
        if path::parent(child) != name { continue; }
        var base: u8[>..] = [];
        if resource_at(child,until,base).meta.exists { return false; }
    }
    if state.creation >= 0 { return true; }
    if until == 0 { return disk::empty_directory(original,state.meta); }
    disk::every_entry(original,state.meta) { item =>
        var child: u8[>..] = [];
        path::join(name,item,child);
        var base: u8[>..] = [];
        resource_at(child,until,base).removed
    }
}

fn add_resource(file: const u8[:], create: bool, overwrite: bool, directory: bool,
                recurse: bool, prior: ResourceState) -> bool {
    let limit = unix::document_limit();
    if file.len > limit-result.paths.len || result.operations.len >= limit/256 { return false; }
    let a = result.paths.len;
    result.paths.append(file);
    let change = ResourceFile { a,result.paths.len,overwrite,directory,recurse,prior,result.operations.len, .. };
    if create {
        result.operations.push(ResourceStep { Operation.Create,result.creates.len });
        result.creates.push(change);
    } else {
        result.operations.push(ResourceStep { Operation.Delete,result.deletes.len });
        result.deletes.push(change);
    }
    event::request_redraw(redraw);
    true
}

fn stage_resource(record: json::WireNode?, create: bool) -> bool {
    var file: u8[>..] = [];
    if !file_name(rpc::string(record,"uri"),file,!create) { return false; }
    let options .= json::member(record,"options");
    var original: u8[>..] = [];
    let prior = resource_at(file,result.operations.len,original);
    if create {
        let overwrite = rpc::boolean(options,"overwrite");
        if prior.meta.exists && !overwrite { return rpc::boolean(options,"ignoreIfExists"); }
        if destination_open(file,false) || (prior.meta.exists && !path::regular(prior.meta)) { return false; }
        // create_path creates missing parents. Represent these in the
        // plan so a subsequent move can use one as its destination.
        for i in 1..file.len {
            if file[i] != '/' { continue; }
            let parent = file[..i];
            let entry = resource_at(parent,result.operations.len,original);
            if entry.meta.exists {
                if !resource_directory(entry,original) { return false; }
            } else if destination_open(parent,false) || !add_resource(parent,true,false,true,false,entry) {
                return false;
            }
        }
        let target = resource_at(file,result.operations.len,original);
        return add_resource(file,true,overwrite,false,false,target);
    }
    let ignore = rpc::boolean(options,"ignoreIfNotExists");
    if !prior.meta.exists { return ignore; }
    if ignore && (prior.meta.mode & 0xf000) == 0xa000 && !path::metadata(original).exists { return true; }
    let recurse = rpc::boolean(options,"recursive");
    let directory = resource_directory(prior,original);
    if directory && !recurse && !planned_empty(file,original,prior,result.operations.len) { return false; }
    add_resource(file,false,false,directory,recurse,prior)
}

fn stage_rename(record: json::WireNode?) -> bool {
    var old: u8[>..] = [];
    var dest: u8[>..] = [];
    if !file_name(rpc::string(record,"oldUri"),old,true) ||
       !file_name(rpc::string(record,"newUri"),dest,true) { return false; }
    if old == dest { return true; }
    let options .= json::member(record,"options");
    let overwrite = rpc::boolean(options,"overwrite");
    let n = result.operations.len;
    var origin: u8[>..] = [];
    var previous: u8[>..] = [];
    let source = resource_at(old,n,origin);
    let target = resource_at(dest,n,previous);
    if target.meta.exists && !overwrite { return rpc::boolean(options,"ignoreIfExists"); }
    let kind = source.meta.mode & 0xf000;
    let directory = resource_directory(source,origin);
    if source.meta.exists && !path::regular(source.meta) && !directory && kind != 0xa000 { return false; }
    if source.removed || (!source.meta.exists && document_index(origin) < 0) { return false; }
    var parent: u8[>..] = [];
    let folder = resource_at(path::parent(dest),n,parent);
    if !resource_directory(folder,parent) || destination_open(dest,directory) { return false; }
    if directory && (path::in_tree(dest,old) || path::in_tree(old,dest)) { return false; }
    if target.meta.exists {
        if !source.meta.exists || (kind == 0x4000) != ((target.meta.mode & 0xf000) == 0x4000) { return false; }
        if kind == 0x4000 {
            if !planned_empty(dest,previous,target,n) { return false; }
        } else if !path::regular(target.meta) && (target.meta.mode & 0xf000) != 0xa000 { return false; }
    }
    let limit = unix::document_limit();
    if old.len+dest.len > limit-result.paths.len || n >= limit/256 { return false; }
    let a = result.paths.len;
    result.paths.append(old);
    let b = result.paths.len;
    result.paths.append(dest);
    result.operations.push(ResourceStep { Operation.Rename,result.renames.len });
    result.renames.push(RenameFile { a,b,b,result.paths.len,overwrite,directory,source,target });
    event::request_redraw(redraw);
    true
}

fn same_resource(a: path::Metadata, b: path::Metadata) -> bool {
    if !a.exists || !b.exists { return a.exists == b.exists; }
    path::same_file(a,b) && ((a.mode ^ b.mode) & 0xf000) == 0
}

fn expected_resource(state: ResourceState) -> path::Metadata {
    if state.creation >= 0 { return result.creates[state.creation].created; }
    state.meta
}

fn plan_matches(name: const u8[:], before: i64, expected: ResourceState, empty: bool = false) -> bool {
    var original: u8[>..] = [];
    let entry = resource_at(name,before,original);
    if entry.creation != expected.creation || entry.removed != expected.removed ||
       (entry.creation < 0 && !same_resource(entry.meta,expected.meta)) { return false; }
    !empty || planned_empty(name,original,entry,before)
}

// Repeat the complete preflight after asynchronous will* callbacks.
// No early mutation can escape if a later path has changed meanwhile.
fn valid_resources() -> bool {
    for step, i in result.operations {
        if step.kind == Operation.Rename {
            let r = result.renames[step.index];
            if !plan_matches(result.paths[r.old_a..r.old_b],i,r.source) ||
               !plan_matches(result.paths[r.new_a..r.new_b],i,r.target,(r.target.meta.mode & 0xf000) == 0x4000) {
                return false;
            }
        } else {
            let create = step.kind == Operation.Create;
            let r = if create { result.creates[step.index] } else { result.deletes[step.index] };
            if !plan_matches(result.paths[r.path_a..r.path_b],i,r.source,!create && r.directory && !r.recurse) {
                return false;
            }
        }
    }
    for file in result.files {
        let start = if file.creation >= 0 { result.creates[file.creation].step+1 } else { 0 };
        if !unshadowed(result.paths[file.path_a..file.path_b],start) { return false; }
    }
    true
}
