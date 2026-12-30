// helix-vcs/src/status.rs. Decode Git's NUL-delimited status directly so file
// names containing tabs, arrows, line breaks and non-ASCII bytes survive.
namespace vcs;

import std;
import os;
import stdx.path;
import stdx.fs;
import platform.linux;
import vcs.diff;

enum ChangeKind { None, Untracked, Added, Modified, Conflict, Deleted, Renamed }

fn label(kind: ChangeKind) -> const u8[:] {
    match kind {
        None => "",
        Untracked => "untracked",
        Added => "added",
        Modified => "modified",
        Conflict => "conflict",
        Deleted => "deleted",
        Renamed => "renamed",
    }
}

struct FileChange {
    path: const u8[:], from: const u8[:] = "", via: const u8[:] = "",
    staged: ChangeKind, unstaged: ChangeKind,
}

fn change_kind(c: u8) -> ChangeKind {
    match c {
        '?' => ChangeKind.Untracked,
        'A' => ChangeKind.Added,
        'M', 'T' => ChangeKind.Modified,
        'D' => ChangeKind.Deleted,
        'R', 'C' => ChangeKind.Renamed,
        'U' => ChangeKind.Conflict,
        _ => ChangeKind.None,
    }
}

fn parse_status<F>(data: const u8[:]) -> bool {
    var p = 0;
    while p < data.len {
        if p + 3 > data.len || data[p + 2] != ' ' { return false; }
        let x = data[p];
        let y = data[p + 1];
        p += 3;
        let size = find(data[p..], "\x00");
        if size <= 0 { return false; }
        let path = data[p..p + size];
        p += size + 1;
        if x == '!' { continue; }
        var original: const u8[:] = data[..0];
        if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
            let from_len = find(data[p..], "\x00");
            if from_len <= 0 { return false; }
            original = data[p..p + from_len];
            p += from_len + 1;
        }
        let conflict = x == 'U' || y == 'U' || (x == y && (x == 'D' || x == 'A'));
        let change = FileChange {
            path: path,
            from: original,
            staged: if x == '?' || conflict { ChangeKind.None } else { change_kind(x) },
            unstaged: if conflict { ChangeKind.Conflict } else if x == ' ' && y == 'A' { ChangeKind.Untracked }
                      else { change_kind(y) },
        };
        if !F(change) { break; }
    }
    true
}

// helix-vcs/src/git.rs::status compares HEAD to the index and the index
// to the worktree separately. Git's porcelain format reports the first set
// of renames, but an ordinary worktree move is a deletion + an untracked
// path. Ask for the deleted index blobs in one read-only plumbing command.
fn index_contents(queries: const u8[:]) -> const u8[:] {
    // All Git versions support LF-framed batch queries. Use -Z only when
    // an index name contains a literal line ending. Blob bodies are always
    // size-delimited, so binary contents work with both formats.
    if queries.len > 0 && queries[queries.len - 1] == 0 { return "cat-file\x00--batch\x00-Z"; }
    "cat-file\x00--batch"
}

fn index_queries(data: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var destinations = false;
    let valid = parse_status(data) { c =>
        if c.unstaged == ChangeKind.Deleted { format(out, ":", c.path, "\x00"); }
        if c.unstaged == ChangeKind.Untracked { destinations = true; }
        true
    };
    if !valid || !destinations { out.clear(); }
    else if find(out, "\n") < 0 && find(out, "\r") < 0 {
        for &c in out { if c == 0 { c = '\n'; } }
    }
    out.len > 0
}

struct Candidate { entry: i64, a: i64, b: i64, next: i64 = -1 }

fn index_candidates(entries: const FileChange[:], blobs: const u8[:], out: Candidate[>..]&) -> bool {
    if blobs.len == 0 { return false; }
    let delimiter = if blobs[blobs.len - 1] == 0 { "\x00" } else { "\n" };
    var p = 0;
    for entry, i in entries {
        if entry.unstaged != ChangeKind.Deleted { continue; }
        let length = find(blobs[p..], delimiter);
        if length < 0 { return false; }
        let header = blobs[p..p + length];
        p += length + 1;
        if ends_with(header, " missing") { continue; }
        let fields = split(header, ' ');
        if fields.len != 3 || (fields[0].len != 40 && fields[0].len != 64) { return false; }
        let size, ok = parse_int(fields[2]);
        if !ok || size < 0 || size >= blobs.len - p || blobs[p + size] != delimiter[0] { return false; }
        if fields[1] == "blob" { out.push(Candidate { entry: i, a: p, b: p + size, .. }); }
        p += size + 1;
    }
    p == blobs.len
}

// Convert a worktree removal plus an untracked file into a single rewrite.
// The stage attached to the older name is looked up after this pass.
fn rename(entries: FileChange[:], source: i64, target: i64) {
    entries[source].unstaged = ChangeKind.None;
    entries[target].unstaged = ChangeKind.Renamed;
    entries[target].from = entries[source].path;
}

fn read_candidate(cwd: const u8[:], name: const u8[:], out: u8[>..]&, budget: i64&) -> bool {
    var file: u8[>..] = [];
    path::join(cwd, name, file);
    let meta = path::metadata(file, false);
    if !path::regular(meta) || meta.size > budget || meta.size > unix::document_limit() { return false; }
    out.clear();
    if !disk::read(file, meta, out) || out.len > budget { return false; }
    budget -= out.len;
    true
}

fn similar(old: const u8[:], new: const u8[:], budget: i64&) -> bool {
    let n = max(old.len, new.len);
    if n > min(old.len, new.len) * 2 || n > budget || find(old, "\x00") >= 0 || find(new, "\x00") >= 0 {
        return false;
    }
    budget -= n;
    var lines: i64[>..] = [];
    var hunks: Hunk[>..] = [];
    if !index_base(old, lines) || !perform_diff(old, lines, new, hunks) { return false; }
    var shared = old.len;
    for h in hunks {
        shared -= lines[h.before_end] - lines[h.before_start];
        if 2 * shared < n { return false; }
    }
    true
}

fn detect_moves(cwd: const u8[:], blobs: const u8[:], entries: FileChange[:]) {
    if blobs.len == 0 { return; }
    var candidates: Candidate[>..] = [];
    if !index_candidates(entries, blobs, candidates) || candidates.len == 0 { return; }
    // A compact collision chain keeps one slot per deleted blob. Compare
    // the bytes before accepting a match, including empty binary blobs.
    var exact: u32[>..] = [];
    exact.resize(candidates.len + candidates.len / 2 + 1, 0);
    for back in candidates.len {
        let i = candidates.len - back - 1;
        let src = candidates[i];
        let key = blobs[src.a..src.b];
        let slot = (key.hash() % (exact.len as u64)) as i64;
        candidates[i].next = (exact[slot] as i64) - 1;
        exact[slot] = (i + 1) as u32;
    }
    var budget = 64 * 1024 * 1024;
    var data: u8[>..] = [];
    var sources = candidates.len;
    var targets = 0;
    for &entry, i in entries {
        if sources <= 0 { return; }
        if entry.unstaged != ChangeKind.Untracked { continue; }
        if !read_candidate(cwd, entry.path, data, budget) { continue; }
        let slot = (data[..].hash() % (exact.len as u64)) as i64;
        var id = (exact[slot] as i64) - 1;
        var prior = -1;
        while id >= 0 {
            let src = candidates[id];
            if blobs[src.a..src.b] == data {
                rename(entries, src.entry, i);
                if prior < 0 { exact[slot] = (src.next + 1) as u32; }
                else { candidates[prior].next = src.next; }
                sources--;
                break;
            }
            prior = id;
            id = src.next;
        }
        if id < 0 { targets++; }
    }
    // gix's rewrite settings use a 50% line-based similarity threshold
    // and a limit of 1,000 candidate pairs after exact matches.
    if sources * targets > 1000 || sources == 0 || targets == 0 { return; }
    var compare_budget = 32 * 1024 * 1024;
    for &entry, i in entries {
        if sources <= 0 { return; }
        if entry.unstaged != ChangeKind.Untracked || !read_candidate(cwd, entry.path, data, budget) { continue; }
        for src in candidates {
            if entries[src.entry].unstaged != ChangeKind.Deleted { continue; }
            if similar(blobs[src.a..src.b], data, compare_budget) {
                rename(entries, src.entry, i);
                sources--;
                break;
            }
        }
    }
}

fn staged_index(entries: const FileChange[:], path: const u8[:]) -> i64 {
    var start = 0;
    var end = entries.len;
    while start < end {
        let middle = (start + end) / 2;
        let order = compare(entries[middle].path, path);
        if order < 0 { start = middle + 1; }
        else if order > 0 { end = middle; }
        else if entries[middle].staged != ChangeKind.None { return middle; }
        else { return -1; }
    }
    -1
}

fn merged_status<F>(cwd: const u8[:], data: const u8[:], blobs: const u8[:]) -> bool {
    var staged: FileChange[>..] = [];
    var working: FileChange[>..] = [];
    let limit = unix::document_limit() / 64;
    var fits = true;
    let valid = parse_status(data) { c =>
        fits = (c.staged == ChangeKind.None || staged.len < limit) &&
               (c.unstaged == ChangeKind.None || working.len < limit);
        if fits && c.staged != ChangeKind.None { staged.push(c); }
        if fits && c.unstaged != ChangeKind.None { working.push(c); }
        fits
    };
    if !valid || !fits { return false; }
    detect_moves(cwd, blobs, working);
    // The Rust provider emits a BTreeMap of worktree paths, then a second
    // one for staged-only paths. Preserve that order for initially tied rows.
    sort(staged) { a, b => compare(a.path, b.path) < 0 };
    sort(working) { a, b => compare(a.path, b.path) < 0 };
    for item in working {
        if item.unstaged == ChangeKind.None { continue; }
        var c = item;
        c.staged = ChangeKind.None;
        var at = staged_index(staged, c.path);
        if at < 0 && c.unstaged == ChangeKind.Renamed { at = staged_index(staged, c.from); }
        if at >= 0 {
            let old = staged[at];
            c.staged = old.staged;
            if old.staged == ChangeKind.Renamed {
                if c.unstaged == ChangeKind.Renamed { c.via = c.from; }
                c.from = old.from;
            }
            staged[at].staged = ChangeKind.None;
        }
        if !F(c) { return true; }
    }
    for item in staged {
        if item.staged == ChangeKind.None { continue; }
        var c = item;
        c.unstaged = ChangeKind.None;
        if !F(c) { return true; }
    }
    true
}
