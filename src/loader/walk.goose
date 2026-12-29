// Directory enumeration for helix-term's file picker and explorer.
namespace walk;

import os;
import loader.ignore;
import loader.glob;
import stdx.path;
import term.settings;
import platform.linux;

struct Directory {
    path_len: i64,
    inode: i64,
    names: i64,
    pos: i64,
    end: i64,
    git: i64,
    rules: i64,
    patterns: glob::Mark,
}

fn vcs_name(name: const u8[:]) -> bool {
    name == ".git" || name == ".pijul" || name == ".jj" || name == ".hg" || name == ".svn"
}

fn compressed(name: const u8[:]) -> bool {
    let ext = path::extension(name);
    if ext.len == 0 || ext.len > 4 { return false; }
    for suffix in ["zip","gz","bz2","zst","lzo","sz","tgz","tbz2","lz","lz4","lzma","z","Z","xz","7z","rar","cab"] {
        if ext == suffix { return true; }
    }
    return false;
}

fn add(out: u8[>..]&, path: const u8[:], directory: bool) {
    if out.len > 0 { out.push('\n'); }
    out.append(path);
    if directory { out.push('/'); }
}

fn push_dir(r: Rules&, stack: Directory[>..]&, names: u8[>..]&, path: const u8[:],
            inode: i64, parent_git: i64) -> bool {
    for frame in stack { if frame.inode == inode { return false; } }
    let start = names.len;
    if !list_dir(path,names) { names.pop_n(names.len - start); return false; }
    let rules = r.list.len;
    let patterns = glob::mark(r.patterns);
    let git = directory_rules(r,path,parent_git);
    stack.push(Directory { path_len:path.len,inode:inode,names:start,pos:start,end:names.len,git:git,
                           rules:rules,patterns:patterns });
    return true;
}

fn flatten_dir(full: u8[>..]&) {
    var listing: u8[>..] = [];
    var seen: i64[>..] = [];
    while true {
        let meta = path::metadata(full);
        if !meta.exists || contains(seen,meta.inode) { break; }
        seen.push(meta.inode);
        listing.clear();
        if !list_dir(full,listing) || listing.len == 0 { break; }
        let entry,rest,_ = split_once(listing,'\n');
        if rest.len > 0 || entry.len == 0 { break; }
        let len = full.len;
        full.push('/');
        full.append(entry);
        if !is_dir(full) { full.pop_n(full.len - len); break; }
    }
}

fn linked_inside(pathname: const u8[:], root: const u8[:]) -> bool {
    var target: u8[>..] = [];
    var absolute: u8[>..] = [];
    if !path::resolve_target(pathname,target) || !path::canonicalize(target,absolute) { return true; }
    return absolute == root || root == "/" ||
           (absolute.len > root.len && starts_with(absolute,root) && absolute[root.len] == '/');
}

// Each stack frame owns its appended range in the name and pattern arenas.
// A subtree restores both lengths before visiting its sibling. This also
// bounds live memory by the directory depth instead of the total file count.
fn enumerate(root: const u8[:], opts: Options, out: u8[>..]&, err: u8[>..]&) -> bool {
    var full: u8[>..] = [];
    if !path::canonicalize(root,full) || !is_dir(full) { format(err,"Not a directory: ",root); return false; }
    if opts.depth == 0 { return true; }
    var base: u8[>..] = [];
    base.append(full);
    let offset = if base.len == 1 { 1 } else { base.len + 1 };
    var patterns = glob::Set {};
    var rules = Rules { patterns:patterns,options:opts, .. };
    let parent_git = initial_rules(rules,base);
    var stack: Directory[>..] = [];
    var names: u8[>..] = [];
    var files_only: u8[>..] = [];
    if !push_dir(rules,stack,names,base,path::metadata(base).inode,parent_git) {
        format(err,"Cannot read directory: ",root);
        return false;
    }
    if opts.explorer && base.len > 1 { add(out,"..",true); }
    while stack.len > 0 {
        let top = stack.len - 1;
        let frame = stack[top];
        if frame.pos >= frame.end {
            names.pop_n(names.len - frame.names);
            rules.list.pop_n(rules.list.len - frame.rules);
            glob::restore(patterns,frame.patterns);
            stack.pop_n(1);
            continue;
        }
        var end = frame.pos;
        while end < frame.end && names[end] != '\n' { end += 1; }
        stack[top].pos = end + 1;
        if end == frame.pos { continue; }
        let name = names[frame.pos..end];
        if !opts.explorer && vcs_name(name) { continue; }
        full.pop_n(full.len - frame.path_len);
        if full.len > 1 { full.push('/'); }
        full.append(name);
        var meta = path::metadata(full,false);
        let symlink = (meta.mode & 0xF000) == 0xA000;
        if symlink {
            if opts.dedup && linked_inside(full,base) { continue; }
            meta = path::metadata(full);
        }
        if !meta.exists { continue; }
        let dir = (meta.mode & 0xF000) == 0x4000;
        if ignored(rules,full,name,dir,frame.git) { continue; }
        if dir {
            if opts.explorer {
                if opts.flatten { flatten_dir(full); }
                add(out,full[offset..],true);
            } else if (!symlink || opts.follow) && (opts.depth < 0 || stack.len < opts.depth) {
                let _ = push_dir(rules,stack,names,full,meta.inode,frame.git);
            }
        } else if path::regular(meta) && !compressed(name) {
            if opts.explorer { add(files_only,full[offset..],false); }
            else { add(out,full[offset..],false); }
        }
    }
    if files_only.len > 0 { add(out,files_only,false); }
    return true;
}

fn files(root: const u8[:], cfg: const editor::Config&, out: u8[>..]&, err: u8[>..]&) -> bool {
    enumerate(root,options(cfg,false),out,err)
}

fn entries(root: const u8[:], cfg: const editor::Config&, out: u8[>..]&, err: u8[>..]&) -> bool {
    enumerate(root,options(cfg,true),out,err)
}
