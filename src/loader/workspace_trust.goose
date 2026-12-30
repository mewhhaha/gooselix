// helix-loader/src/workspace_trust.rs. Trust entries are shared with
// Helix. A changed .helix directory invalidates explicit configuration trust.
namespace trust;
import os;
import stdx.string_list;
import binary;
import stdx.path;
import stdx.directory;
import view.encoding;
import stdx.env;
import stdx.wtime.digest;
import loader.glob;
import term.settings;

enum Status { Trusted, Untrusted, Stale, Excluded }

fn storage(root: const u8[:], out: u8[>..]&) -> bool {
    if !env("XDG_DATA_HOME",out) || out.len == 0 {
        if !env("HOME",out) || out.len == 0 { return false; }
        out.append("/.local/share");
    }
    out.append("/helix/workspace_trust/");
    wrt::sha256_hex(root,out);
    return true;
}

fn field(out: u8[>..]&, value: const u8[:]) {
    binary::write_u64le(out,value.len as u64);
    out.append(value);
}

struct Level { path_len: i64, pos: i64, end: i64 }

// Directory enumeration is sorted per component, just like PathBuf::sort.
// Symlinks to files contribute the target's contents, never descend into
// a symlinked directory.
fn hash(root: const u8[:], out: u8[>..]&, capture: const u8[:], snapshot: u8[>..]&) -> bool {
    var folder: u8[>..] = [];
    path::join(root,".helix",folder);
    let meta = path::metadata(folder);
    if !path::directory(meta) { return true; }
    // The top-level directory may itself be a dotfiles symlink.
    var name: u8[>..] = [];
    if !path::resolve_target(folder,name) { return false; }
    var entries: u8[>..] = [];
    if !disk::sorted_entries(name,meta,entries) { return false; }
    var stack: Level[>..] = [];
    stack.push(Level { path_len:name.len, pos:0, end:entries.len });
    let relative = name.len+1;
    var content: u8[>..] = [];
    var material: u8[>..] = [];
    var label: u8[>..] = [];
    while stack.len > 0 {
        let i = stack.len-1;
        let level = stack[i];
        if level.pos >= level.end {
            let _ = stack.pop();
            if stack.len > 0 { entries.pop_n(entries.len-stack[stack.len-1].end); }
            continue;
        }
        var end = level.pos;
        while end < level.end && entries[end] != 0 { end += 1; }
        stack[i].pos = end+1;
        if end == level.pos { continue; }
        name.pop_n(name.len-level.path_len);
        name.push('/');
        name.append(entries[level.pos..end]);
        let direct = path::metadata(name,false);
        if !direct.exists { return false; }
        if (direct.mode&0xf000) == 0x4000 {
            let at = entries.len;
            if !disk::sorted_entries(name,direct,entries) { return false; }
            stack.push(Level { path_len:name.len, pos:at, end:entries.len });
        } else if path::regular(direct) || ((direct.mode&0xf000) == 0xa000 && path::regular(path::metadata(name))) {
            content.clear();
            if !read_file(name,content) { return false; }
            // PathBuf sorting uses native components. Hashing then uses
            // to_string_lossy, including for non-UTF-8 Linux filenames.
            label.clear();
            encoding::append_lossy(name[relative..],label);
            field(material,label);
            field(material,content);
            if name[relative..] == capture { snapshot.append(content); }
        }
    }
    if material.len > 0 {
        out.append("sha256:");
        wrt::sha256_hex(material,out);
    }
    return true;
}

// Use the very bytes covered by the trust record when loading executable
// grammar sources. A second read could observe a different file.
fn snapshot_status(root: const u8[:], capture: const u8[:], snapshot: u8[>..]&) -> Status {
    snapshot.clear();
    var file: u8[>..] = [];
    var record: u8[>..] = [];
    if !storage(root,file) || !read_file(file,record) { return Status.Untrusted; }
    var expected: u8[>..] = [];
    var path_ok = false;
    var excluded = false;
    for line in split(record,'\n') {
        let key,value,ok = split_once(line,'=');
        if !ok { continue; }
        if trim(key) == "path" { path_ok = trim(value) == root; }
        if trim(key) == "hash" { expected.append(trim(value)); }
        if trim(key) == "excluded" { excluded = trim(value) == "true"; }
    }
    if !path_ok { return Status.Untrusted; }
    if excluded { return Status.Excluded; }
    var current: u8[>..] = [];
    if !hash(root,current,capture,snapshot) || current != expected {
        snapshot.clear();
        return Status.Stale;
    }
    return Status.Trusted;
}

fn status(root: const u8[:]) -> Status {
    var unused: u8[>..] = [];
    return snapshot_status(root,"",unused);
}

fn change(root: const u8[:], command: const u8[:]) -> bool {
    var file: u8[>..] = [];
    if !storage(root,file) || find(root,"\n") >= 0 { return false; }
    if command == "workspace-untrust" { return !file_exists(file) || delete_file(file); }
    let excluded = command == "workspace-exclude";
    var digest: u8[>..] = [];
    var unused: u8[>..] = [];
    if !excluded && !hash(root,digest,"",unused) { return false; }
    var contents: u8[>..] = [];
    format(contents,"path = ",root,"\n");
    if digest.len > 0 { format(contents,"hash = ",digest,"\n"); }
    format(contents,"excluded = ",if excluded { "true" } else { "false" },"\n");
    return path::mkdir_all(path::parent(file)) && write_file_atomic(file,contents);
}

fn local_config(root: const u8[:]) -> bool {
    var name: u8[>..] = [];
    for file in [".helix/config.toml",".helix/languages.toml"] {
        name.clear();
        path::join(root,file,name);
        if file_exists(name) { return true; }
    }
    return false;
}

fn allowed(c: const editor::Config&, root: const u8[:], state: Status) -> bool, bool {
    if state == Status.Excluded { return false,false; }
    if state == Status.Trusted || c.trust_level == 2 { return true,true; }
    var g = glob::Set {};
    var expanded: u8[>..] = [];
    for entry in split(c.trusted,0) {
        if entry.len == 0 || !string_list::usable(entry) { continue; }
        expanded.clear();
        path::expand(entry,expanded);
        let pattern,ok = glob::compile(g,expanded,false);
        if ok && glob::matches(g,pattern,root) { return true,true; }
    }
    return false,c.trust_level == 1 || state == Status.Stale;
}
