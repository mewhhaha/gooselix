// Directory enumeration for helix-term's file picker and explorer.
namespace walk;

import os;
import loader.ignore;
import loader.glob;
import stdx.path;
import stdx.remove;
import stdx.directory;
import term.settings;
import view.encoding;
import platform.linux;

enum EntryKind { File, Directory, Symlink }

// A directory keeps its entries sorted by name, each one as its type and its
// name with a NUL after it.
struct Directory {
    path_len: i64,
    meta: path::Metadata,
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
    let dot = path::last_separator(name, '.');
    if dot < 0 { return false; }
    let ext = name[dot+1..];
    if ext.len == 0 || ext.len > 4 { return false; }
    for suffix in ["zip", "gz", "bz2", "zst", "lzo", "sz", "tgz", "tbz2", "lz", "lz4", "lzma", "z", "Z", "xz", "7z", "rar", "cab"] {
        if ext == suffix { return true; }
    }
    return false;
}

// Directory entries are opaque Linux byte strings. Only NUL is safe as
// a separator. Convert to single-line labels when publishing to the UI.
fn add(out: u8[>..]&, path: const u8[:], directory: bool) {
    if out.len > 0 { out.push(0); }
    out.append(path);
    if directory { out.push('/'); }
}

// WalkDir reports a followed link to a directory above it as an error.
fn loops(stack: const Directory[:], meta: path::Metadata) -> bool {
    for frame in stack { if path::same_file(frame.meta, meta) { return true; } }
    return false;
}

struct Entry { kind: u8, start: i64, past: i64 }

// The same listing tells which files with rules the directory has.
fn read_entries(dir: const u8[:], meta: path::Metadata, out: u8[>..]&, sources: RuleFiles&) -> bool {
    var names: u8[>..] = [];
    var entries: Entry[>..] = [];
    let room = unix::document_limit()-out.len;
    let ok = disk::every_entry_with_type(dir, meta) { name, kind =>
        if names.len+2*entries.len+name.len+2 > room { return false; }
        if name[0] == '.' { note_rules(sources, name); }
        entries.push(Entry { kind: kind, start: names.len, past: names.len+name.len });
        names.append(name);
        true
    };
    if !ok { return false; }
    let bytes = names[..];
    sort(entries) { a, b => compare(bytes[a.start..a.past], bytes[b.start..b.past]) < 0 };
    for entry in entries {
        out.push(entry.kind);
        out.append(bytes[entry.start..entry.past]);
        out.push(0);
    }
    true
}

fn push_dir(r: Rules&, stack: Directory[>..]&, names: u8[>..]&, dir: const u8[:],
            meta: path::Metadata, parent_git: i64, symlink: bool = false) -> bool {
    if symlink && loops(stack, meta) { return false; }
    let start = names.len;
    var target: u8[>..] = [];
    if symlink && !path::resolve_target(dir, target) { return false; }
    var sources = RuleFiles { git: false, jj: false, gitignore: false, ignore: false, helix: false };
    if !read_entries(if symlink { target[..] } else { dir }, meta, names, sources) { return false; }
    let rules = r.list.len;
    let patterns = glob::mark(r.patterns);
    let git = directory_rules(r, dir, parent_git, false, sources);
    stack.push(Directory { path_len: dir.len, meta: meta, names: start, pos: start, end: names.len, git: git,
                           rules: rules, patterns: patterns });
    return true;
}

fn linked_inside(pathname: const u8[:], root: const u8[:]) -> bool {
    var absolute: u8[>..] = [];
    if !physical(pathname, absolute) { return true; }
    return absolute == root || root == "/" ||
           (absolute.len > root.len && starts_with(absolute, root) && absolute[root.len] == '/');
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
    listing: u8[>..] = [],
    flattening: bool = false,
    parent_pending: bool = false,
    offset: i64 = 0,
    opts: Options = Options {},
}

// An explorer row can span a deep chain of single-directory children.
// Check the deadline between children and publish only completed rows.
// The kernel's limit on links ends a chain through a link to itself.
fn flatten_step(w: Walker&) -> bool {
    let meta = path::metadata(w.full);
    if !meta.exists { return false; }
    w.listing.clear();
    var target: u8[>..] = [];
    if !path::resolve_target(w.full, target) { return false; }
    // A second name rules out flattening, regardless of type or ignores.
    let single = disk::every_entry(target, meta) { entry =>
        if w.listing.len > 0 { return false; }
        w.listing.append(entry);
        true
    };
    if !single || w.listing.len == 0 { return false; }
    let len = w.full.len;
    w.full.push('/');
    w.full.append(w.listing);
    if path::directory(w.full) { return true; }
    w.full.pop_n(w.full.len - len);
    return false;
}

fn resolve_root(w: Walker&, root: const u8[:], err: u8[>..]&) -> bool {
    if !path::canonicalize(root, w.original) {
        format(err, "Invalid directory: ", root);
        return false;
    }
    if !physical(w.original, w.base) {
        w.base.clear();
        w.base.append(w.original);
    }
    if w.original != w.base { w.logical.append(w.original); }
    w.full.append(w.base);
    w.offset = if w.base.len == 1 { 1 } else { w.base.len + 1 };
    return true;
}

fn begin(w: Walker&, rules: Rules&, root: const u8[:], err: u8[>..]&) -> bool {
    if !resolve_root(w, root, err) { return false; }
    if rules.options.depth == 0 { return true; }
    let parent_git = initial_rules(rules, w.base, w.original);
    // The ignore walker skips a directory that it cannot read, even the root.
    // A picker beside a file in a missing directory opens without any files.
    let _ = push_dir(rules, w.stack, w.names, w.base, path::metadata(w.base), parent_git);
    w.parent_pending = rules.options.explorer && w.original.len > 1;
    return true;
}

// Directory reads are sorted by name. Resume a depth-first traversal at
// the next entry, preserving the file order from WalkBuilder::sort_by_file_name.
// A negative deadline drains the walk synchronously for callers of files().
fn advance(w: Walker&, rules: Rules&, out: u8[>..]&, deadline_ns: i64) -> bool {
    let opts = rules.options;
    // Reading a directory takes longer than looking at one of its entries.
    const ROUND = 64;
    var steps = 0;
    while w.parent_pending || w.stack.len > 0 {
        if deadline_ns >= 0 && steps == 0 {
            if clock_ns() >= deadline_ns { return true; }
            steps = ROUND;
        }
        steps -= 1;
        if w.parent_pending { add(out, "..", true); w.parent_pending = false; continue; }
        if w.flattening {
            if flatten_step(w) { continue; }
            add(out, w.full[w.offset..], true);
            w.flattening = false;
            continue;
        }
        let top = w.stack.len - 1;
        let frame = w.stack[top];
        if frame.pos >= frame.end {
            w.names.pop_n(w.names.len - frame.names);
            rules.list.pop_n(rules.list.len - frame.rules);
            glob::restore(rules.patterns, frame.patterns);
            w.stack.pop_n(1);
            continue;
        }
        let first = frame.pos+1;
        var end = first;
        while w.names[end] != 0 { end += 1; }
        w.stack[top].pos = end + 1;
        let kind = w.names[frame.pos];
        let name = w.names[first..end];
        if !opts.explorer && vcs_name(name) { continue; }
        w.full.pop_n(w.full.len - frame.path_len);
        if w.full.len > 1 { w.full.push('/'); }
        w.full.append(name);
        // The listing already tells that an entry is a regular file.
        var meta = if kind == disk::DT_REG { path::Metadata { exists: true, mode: 0x8000, .. } }
                   else { path::metadata(w.full, false) };
        let symlink = (meta.mode & 0xF000) == 0xA000;
        if symlink {
            if opts.dedup && linked_inside(w.full, w.base) { continue; }
            meta = path::metadata(w.full);
        }
        if !meta.exists && (!opts.explorer || opts.follow || !symlink) { continue; }
        let dir = (meta.mode & 0xF000) == 0x4000;
        if w.logical.len != 0 {
            w.logical.pop_n(w.logical.len-w.original.len);
            if w.base.len == 1 { w.logical.push('/'); }
            w.logical.append(w.full[w.base.len..]);
        }
        // The ignore and file-type filters see a link's own type when
        // following is off. Explorer presentation still uses its target.
        let entry_dir = dir && (!symlink || opts.follow);
        if !entry_dir && !opts.all_files && compressed(name) { continue; }
        if ignored(rules, w.full, name, entry_dir, frame.git, w.logical) { continue; }
        if dir {
            if opts.explorer {
                if symlink && opts.follow && loops(w.stack, meta) { continue; }
                if opts.flatten { w.flattening = true; }
                else { add(out, w.full[w.offset..], true); }
            } else if (!symlink || opts.follow) && (opts.depth < 0 || w.stack.len < opts.depth) {
                let _ = push_dir(rules, w.stack, w.names, w.full, meta, frame.git, symlink);
                steps = max(0, steps-ROUND/4);
            }
        } else if opts.explorer || path::regular(meta) {
            if opts.explorer { add(w.files_only, w.full[w.offset..], false); }
            else { add(out, w.full[w.offset..], false); }
        }
    }
    if w.files_only.len > 0 { add(out, w.files_only, false); }
    return false;
}

// The picker, explorer and search share one foreground walk. Blocking calls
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
    pending_walk.files_only.clear();
    pending_walk.listing.clear();
    pending_walk.flattening = false;
    pending_walk.parent_pending = false;
    pending_rules.clear();
    glob::restore(pending_patterns, glob::Mark { code: 0, intervals: 0, bytes: 0 });
}

fn begin_files(root: const u8[:], cfg: const editor::Config&, err: u8[>..]&,
               all_files: bool = false, explorer: bool = false) -> bool {
    cancel_files();
    pending_walk.opts = options(cfg, explorer);
    pending_walk.opts.all_files = all_files;
    var rules = Rules { patterns: pending_patterns, list: pending_rules, options: pending_walk.opts };
    return begin(pending_walk, rules, root, err);
}

fn next_files(out: u8[>..]&, deadline_ns: i64) -> bool {
    var rules = Rules { patterns: pending_patterns, list: pending_rules, options: pending_walk.opts };
    let pending = advance(pending_walk, rules, out, deadline_ns);
    if !pending { cancel_files(); }
    return pending;
}

fn enumerate(root: const u8[:], opts: Options, out: u8[>..]&, err: u8[>..]&) -> bool {
    var w = Walker {};
    var patterns = glob::Set {};
    var list: Rule[>..] = [];
    var rules = Rules { patterns: patterns, list: list, options: opts };
    if !begin(w, rules, root, err) { return false; }
    let _ = advance(w, rules, out, -1);
    return true;
}

// The command prompt walks a single directory. Directory entries already
// supply their type on most filesystems. Only unknown types and symlinks
// need a separate lookup. Ignore rules use the link's type, whereas the
// :cd filter and :open trailing slash use its target.
fn completion_entry(w: Walker&, rules: Rules&, name: const u8[:], kind: u8, git: i64,
                    directory: bool, absolute: bool, out: u8[>..]&, kinds: EntryKind[>..]&) {
    if !encoding::valid_utf8(name) { return; }
    var link = kind == disk::DT_LNK;
    var dir = kind == disk::DT_DIR;
    if kind == disk::DT_UNKNOWN || link || rules.list.len > 0 {
        w.full.pop_n(w.full.len-w.base.len);
        if w.base.len > 1 { w.full.push('/'); }
        w.full.append(name);
        if kind == disk::DT_UNKNOWN {
            let meta = path::metadata(w.full, false);
            if !meta.exists { return; }
            dir = (meta.mode & 0xF000) == 0x4000;
            link = (meta.mode & 0xF000) == 0xA000;
        }
        if rules.list.len > 0 {
            if w.logical.len != 0 {
                w.logical.pop_n(w.logical.len-w.original.len);
                if w.logical.len > 1 { w.logical.push('/'); }
                w.logical.append(name);
            }
            if ignored(rules, w.full, name, dir, git, w.logical) { return; }
        }
        if link { dir = path::directory(w.full); }
    }
    if directory && !dir { return; }
    if absolute {
        if out.len > 0 { out.push(0); }
        path::join(w.original, name, out);
        if dir && !directory { out.push('/'); }
    } else { add(out, name, dir && !directory); }
    kinds.push(if link { EntryKind.Symlink } else if dir { EntryKind.Directory } else { EntryKind.File });
}

// ui::completers::filename_impl retains native directory order for tied
// fuzzy scores and sorts unfiltered results after adding directory suffixes.
fn completion_names(root: const u8[:], directory: bool, out: u8[>..]&, kinds: EntryKind[>..]&,
                    absolute: bool = false) {
    let opts = Options { parents: true, ignore: true, git_ignore: true, git_global: true,
                         git_exclude: true, depth: 1, helix_ignore: false, .. };
    var w = Walker {};
    var patterns = glob::Set {};
    var list: Rule[>..] = [];
    var rules = Rules { patterns: patterns, list: list, options: opts };
    var err: u8[>..] = [];
    if !resolve_root(w, root, err) || !path::directory(w.original) { return; }
    // For a bare tilde the root itself also has a nonempty absolute
    // label. A normal relative walk filters this empty first result.
    if absolute {
        if !encoding::valid_utf8(w.original) { return; }
        add(out, w.original, !directory && w.original.len > 1);
        kinds.push(EntryKind.Directory);
    }
    let parent_git = initial_rules(rules, w.base, w.original);
    let git = directory_rules(rules, w.base, parent_git);
    let _ = disk::every_entry_with_type(w.base, path::metadata(w.base)) { item, kind =>
        completion_entry(w, rules, item, kind, git, directory, absolute, out, kinds);
        true
    };
}

fn files(root: const u8[:], cfg: const editor::Config&, out: u8[>..]&, err: u8[>..]&) -> bool {
    enumerate(root, options(cfg, false), out, err)
}

fn entries(root: const u8[:], cfg: const editor::Config&, out: u8[>..]&, err: u8[>..]&) -> bool {
    enumerate(root, options(cfg, true), out, err)
}
