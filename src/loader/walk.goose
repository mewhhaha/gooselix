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
    let dot = path::last_separator(name,'.');
    if dot < 0 { return false; }
    let ext = name[dot+1..];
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
            inode: i64, parent_git: i64, symlink: bool = false) -> bool {
    if symlink { for frame in stack { if frame.inode == inode { return false; } } }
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

// Canonicalize every path component for WalkBuilder's symlink filter.
// Merely reading the last link misses targets inside a linked directory.
// The picker still emits names relative to the root supplied by its caller.
fn physical(pathname: const u8[:], out: u8[>..]&) -> bool {
    if !starts_with(pathname,"/") { return false; }
    var rest: u8[>..] = [];
    var target: u8[>..] = [];
    var link: u8[4096] = [0;4096];
    rest.append(pathname);
    out.push('/');
    var p = 1;
    var links = 0;
    while p < rest.len {
        let start = p;
        while p < rest.len && rest[p] != '/' { p += 1; }
        let piece = rest[start..p];
        if piece.len == 0 || piece == "." { p += 1; continue; }
        if piece == ".." {
            let parent = path::parent(out).len;
            out.pop_n(out.len-parent);
            p += 1;
            continue;
        }
        let n = out.len;
        if out.len > 1 { out.push('/'); }
        out.append(piece);
        let len = unix::hx_readlink(out,link[..]);
        if len == -22 { p += 1; continue; }
        if len <= 0 || len >= link.len || links >= 40 { return false; }
        links += 1;
        out.pop_n(out.len-(if link[0] == '/' { 1 } else { n }));
        target.clear();
        target.append(link[..len]);
        target.append(rest[p..]);
        rest.clear();
        rest.append(target);
        p = 0;
    }
    return true;
}

fn linked_inside(pathname: const u8[:], root: const u8[:]) -> bool {
    var absolute: u8[>..] = [];
    if !physical(pathname,absolute) { return true; }
    return absolute == root || root == "/" ||
           (absolute.len > root.len && starts_with(absolute,root) && absolute[root.len] == '/');
}

// Each stack frame owns its appended range in the name and pattern arenas.
// A subtree restores both lengths before visiting its sibling. No reference
// to the document, configuration or output survives an enumeration step.
root struct Walker {
    original: u8[>..] = [],
    logical: u8[>..] = [],
    base: u8[>..] = [],
    full: u8[>..] = [],
    names: u8[>..] = [],
    stack: Directory[>..] = [],
    files_only: u8[>..] = [],
    offset: i64 = 0,
    opts: Options = Options {},
}

fn begin(w: Walker&, rules: Rules&, root: const u8[:], err: u8[>..]&) -> bool {
    if !path::canonicalize(root,w.original) || !is_dir(w.original) {
        format(err,"Not a directory: ",root);
        return false;
    }
    if rules.options.depth == 0 { return true; }
    if !physical(w.original,w.base) {
        w.base.clear();
        w.base.append(w.original);
    }
    if w.original != w.base { w.logical.append(w.original); }
    w.full.append(w.base);
    w.offset = if w.base.len == 1 { 1 } else { w.base.len + 1 };
    let parent_git = initial_rules(rules,w.base,w.original);
    if !push_dir(rules,w.stack,w.names,w.base,path::metadata(w.base).inode,parent_git) {
        format(err,"Cannot read directory: ",root);
        return false;
    }
    return true;
}

// Directory reads are sorted by list_dir. Resume a depth-first traversal at
// the next entry, preserving the file order from WalkBuilder::sort_by_file_name.
// A negative deadline drains the walk synchronously for callers of files().
fn advance(w: Walker&, rules: Rules&, out: u8[>..]&, deadline_ns: i64) -> bool {
    let opts = rules.options;
    while w.stack.len > 0 {
        if deadline_ns >= 0 && clock_ns() >= deadline_ns { return true; }
        let top = w.stack.len - 1;
        let frame = w.stack[top];
        if frame.pos >= frame.end {
            w.names.pop_n(w.names.len - frame.names);
            rules.list.pop_n(rules.list.len - frame.rules);
            glob::restore(rules.patterns,frame.patterns);
            w.stack.pop_n(1);
            continue;
        }
        var end = frame.pos;
        while end < frame.end && w.names[end] != '\n' { end += 1; }
        w.stack[top].pos = end + 1;
        if end == frame.pos { continue; }
        let name = w.names[frame.pos..end];
        if !opts.explorer && vcs_name(name) { continue; }
        w.full.pop_n(w.full.len - frame.path_len);
        if w.full.len > 1 { w.full.push('/'); }
        w.full.append(name);
        var meta = path::metadata(w.full,false);
        let symlink = (meta.mode & 0xF000) == 0xA000;
        if symlink {
            if opts.dedup && linked_inside(w.full,w.base) { continue; }
            meta = path::metadata(w.full);
        }
        if !meta.exists && (!opts.explorer || opts.follow || !symlink) { continue; }
        let dir = (meta.mode & 0xF000) == 0x4000;
        if w.logical.len != 0 {
            w.logical.pop_n(w.logical.len-w.original.len);
            if w.base.len == 1 { w.logical.push('/'); }
            w.logical.append(w.full[w.base.len..]);
        }
        if ignored(rules,w.full,name,dir && (!symlink || opts.follow),frame.git,w.logical) { continue; }
        if dir {
            if opts.explorer {
                if opts.flatten { flatten_dir(w.full); }
                add(out,w.full[w.offset..],true);
            } else if (!symlink || opts.follow) && (opts.depth < 0 || w.stack.len < opts.depth) {
                let _ = push_dir(rules,w.stack,w.names,w.full,meta.inode,frame.git,symlink);
            }
        } else if (opts.explorer || path::regular(meta)) && (opts.all_files || !compressed(name)) {
            if opts.explorer { add(w.files_only,w.full[w.offset..],false); }
            else { add(out,w.full[w.offset..],false); }
        }
    }
    if w.files_only.len > 0 { add(out,w.files_only,false); }
    return false;
}

// The picker and global search share one foreground walk. Blocking calls
// use their own state so an explorer refresh cannot consume pending files.
var pending_walk = Walker {};
var pending_patterns = glob::Set {};
var pending_rules: Rule[>..] = [];

fn cancel_files() {
    pending_walk.stack.clear();
    pending_walk.names.clear();
    pending_walk.full.clear();
    pending_walk.base.clear();
    pending_walk.original.clear();
    pending_walk.logical.clear();
    pending_rules.clear();
    glob::restore(pending_patterns,glob::Mark { code:0,intervals:0,bytes:0 });
}

fn begin_files(root: const u8[:], cfg: const editor::Config&, err: u8[>..]&, all_files: bool = false) -> bool {
    cancel_files();
    pending_walk.opts = options(cfg,false);
    pending_walk.opts.all_files = all_files;
    var rules = Rules { patterns:pending_patterns,list:pending_rules,options:pending_walk.opts };
    return begin(pending_walk,rules,root,err);
}

fn next_files(out: u8[>..]&, deadline_ns: i64) -> bool {
    var rules = Rules { patterns:pending_patterns,list:pending_rules,options:pending_walk.opts };
    let pending = advance(pending_walk,rules,out,deadline_ns);
    if !pending { cancel_files(); }
    return pending;
}

fn enumerate(root: const u8[:], opts: Options, out: u8[>..]&, err: u8[>..]&) -> bool {
    var w = Walker {};
    var patterns = glob::Set {};
    var list: Rule[>..] = [];
    var rules = Rules { patterns:patterns,list:list,options:opts };
    if !begin(w,rules,root,err) { return false; }
    if opts.explorer && w.base.len > 1 { add(out,"..",true); }
    let _ = advance(w,rules,out,-1);
    return true;
}

fn files(root: const u8[:], cfg: const editor::Config&, out: u8[>..]&, err: u8[>..]&) -> bool {
    enumerate(root,options(cfg,false),out,err)
}

fn entries(root: const u8[:], cfg: const editor::Config&, out: u8[>..]&, err: u8[>..]&) -> bool {
    enumerate(root,options(cfg,true),out,err)
}
