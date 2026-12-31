// helix-vcs/src/status.rs. Decode Git's NUL-delimited status directly so file
// names containing tabs, arrows, line breaks and non-ASCII bytes survive.
namespace vcs;

import std;
import os;
import stdx.path;
import platform.linux;
import vcs.diff;
import vcs.rewrites;
import vcs.blob_name;
import vcs.clean;
import vcs.tracked;
import vcs.partial;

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
    staged: ChangeKind, unstaged: ChangeKind, mode_changed: bool = false,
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

struct StatusMeta {
    mode: u8 = NO_REWRITE, oid: const u8[:] = "",
    head_mode: u8 = NO_REWRITE, head_oid: const u8[:] = "",
    marker: i64 = -1, gitlink: bool = false,
}

fn entry_mode(raw: const u8[:]) -> u8 {
    if raw == "120000" { return LINK; }
    if raw == "100644" || raw == "100755" { return REGULAR; }
    NO_REWRITE
}

// Porcelain v2 retains the index mode (including symlinks), object ID,
// intent-to-add state and all four modes of an unmerged path. Only the
// metadata fields are space-separated. Paths occupy the rest of the record.
fn parse_status<F>(data: const u8[:]) -> bool {
    var p = 0;
    while p < data.len {
        let size = find(data[p..], "\x00");
        if size <= 2 || data[p + 1] != ' ' { return false; }
        let row = data[p..p + size];
        let marker = p + 3;
        p += size + 1;
        if row[0] == '!' { continue; }
        let none = ChangeKind.None;
        if row[0] == '?' {
            // With --untracked-files=all only a nested repository keeps
            // the trailing separator. The Rust walk reports its own path.
            let repository = row[row.len-1] == '/';
            let path = row[2..row.len - (if repository { 1 } else { 0 })];
            if path.len == 0 { return false; }
            let mode = if repository { NO_REWRITE } else { REGULAR };
            if !F(FileChange { path: path, staged: none, unstaged: ChangeKind.Untracked, .. },
                  StatusMeta { mode: mode, .. }) { break; }
            continue;
        }
        let count = match row[0] { '1' => 8, '2' => 9, 'u' => 10, _ => 0 };
        if count == 0 { return false; }
        var fields: const u8[:][..10] = [];
        var at = 0;
        for i in count {
            let end = find(row[at..], " ");
            if end <= 0 { return false; }
            fields.push(row[at..at + end]);
            at += end + 1;
        }
        let path = row[at..];
        if path.len == 0 || fields[1].len != 2 { return false; }
        if row[0] == 'u' {
            // gix's directory walk reports paths without an 'ours' index
            // entry as untracked when a copy remains in the worktree.
            let untracked = fields[4] == "000000" && fields[6] != "000000";
            let kind = if untracked { ChangeKind.Untracked } else { ChangeKind.Conflict };
            if !F(FileChange { path: path, staged: none, unstaged: kind, .. }, StatusMeta {}) { break; }
            continue;
        }
        let x = fields[1][0];
        let y = fields[1][1];
        let mode = entry_mode(fields[4]);
        var original = row[..0];
        var staged = change_kind(x);
        var unstaged = change_kind(y);
        if row[0] == '2' {
            let from_len = find(data[p..], "\x00");
            if from_len <= 0 { return false; }
            original = data[p..p + from_len];
            p += from_len + 1;
            // Git folds intent-to-add destinations into worktree renames.
            // gix keeps the removed index entry and the intent separate.
            if y == 'R' {
                if !F(FileChange { path: original, staged: none, unstaged: ChangeKind.Deleted, .. },
                      StatusMeta { mode: mode, oid: fields[7], .. }) { break; }
                original = row[..0];
                unstaged = ChangeKind.Untracked;
            } else if x == 'R' && empty_blob(fields[6]) {
                // gix::diff::Rewrites excludes empty source blobs.
                if !F(FileChange { path: original, staged: ChangeKind.Deleted, unstaged: none, .. },
                      StatusMeta {}) { break; }
                original = row[..0];
                staged = ChangeKind.Added;
            }
        }
        // The index walker reports a missing file when a repository
        // replaces it. The reverse transition leaves an untracked file.
        if y == 'T' && fields[5] == "160000" { unstaged = ChangeKind.Deleted; }
        if y == 'A' || (y == 'T' && fields[4] == "160000") { unstaged = ChangeKind.Untracked; }
        let change = FileChange { path: path, from: original, staged: staged, unstaged: unstaged,
                                  mode_changed: y == 'M' && mode == REGULAR &&
                                                entry_mode(fields[5]) == REGULAR && fields[4] != fields[5], .. };
        let source_mode = if unstaged == ChangeKind.Untracked { NO_REWRITE } else { mode };
        let meta = StatusMeta { mode: source_mode, oid: fields[7], head_mode: entry_mode(fields[3]),
                                head_oid: fields[6], marker: marker, gitlink: fields[4] == "160000" };
        if !F(change, meta) { break; }
    }
    true
}

// Git and gix can disagree even without a warning (such as a legacy
// encoding unknown to gix). Check attributes for modified regular paths.
// Skip paths already verified by the warning pass and bound the potential
// ls-files arguments. Modified entries come first in the attribute query.
fn modified_queries(data: const u8[:], warnings: const u8[:], quotes: const i64[:], out: u8[>..]&) {
    if find(data,"M N... ") < 0 { return; }
    var count = 0;
    let valid = parse_status(data) { c, meta =>
        if c.unstaged == ChangeKind.Modified && meta.mode == REGULAR &&
           meta.marker >= 0 && data[meta.marker] == 'M' && c.path.len < 4096 &&
           out.len+c.path.len+1 <= 65536 && !mentioned(warnings,quotes,c.path) {
            format(out,c.path,"\x00");
            count++;
        }
        count < 512
    };
    if !valid { out.clear(); }
}

// An exact move can be resolved without fetching any blob data. Avoid
// building or sorting either side of the list in the common one-sided case.
fn possible_stage_moves(data: const u8[:]) -> bool {
    find(data, "1 D") >= 0 && find(data, "1 A") >= 0
}

fn stage_pairs(data: const u8[:], sources: Rewrite[>..]&, targets: Rewrite[>..]&) -> bool {
    if !possible_stage_moves(data) { return false; }
    var row = 0;
    var usable = true;
    let limit = unix::document_limit() / 64;
    let valid = parse_status(data) { c, meta =>
        if c.staged == ChangeKind.Deleted && meta.head_mode != NO_REWRITE {
            usable = valid_oid(meta.head_oid) && sources.len < limit;
            if usable { sources.push(Rewrite { entry: row, oid: meta.head_oid, mode: meta.head_mode, .. }); }
        } else if c.staged == ChangeKind.Added && meta.mode != NO_REWRITE {
            usable = valid_oid(meta.oid) && targets.len < limit;
            if usable { targets.push(Rewrite { entry: row, oid: meta.oid, mode: meta.mode, .. }); }
        }
        if c.staged != ChangeKind.None { row++; }
        usable
    };
    valid && usable && pair_objects(sources, targets)
}

// Read the exact blobs identified in this status snapshot. An object ID
// never needs path quoting or Git's newer NUL-delimited cat-file protocol.
// The staged part of the batch is followed by the index-to-worktree part.
fn index_queries(data: const u8[:], out: u8[>..]&, names: bool = false, prefix: const u8[:] = "") -> bool {
    out.clear();
    out.append(prefix);
    if !names {
        var before: Rewrite[>..] = [];
        var after: Rewrite[>..] = [];
        if stage_pairs(data, before, after) {
            request_blobs(before, out);
            request_blobs(after, out);
        }
    }
    let stage_len = out.len;
    var destinations = false;
    var sources = false;
    var usable = true;
    let valid = parse_status(data) { c, meta =>
        if c.unstaged == ChangeKind.Deleted {
            sources = true;
            usable = valid_oid(meta.oid);
            if usable && !names { format(out, meta.oid, "\n"); }
        }
        if c.unstaged == ChangeKind.Untracked && meta.mode != NO_REWRITE {
            destinations = true;
            if names { format(out, c.path, "\x00"); }
        }
        usable
    };
    if !valid || (!names && !sources) || !destinations || !usable { out.pop_n(out.len - stage_len); }
    out.len > 0
}

struct Candidate { entry: i64, a: i64, b: i64, oid: const u8[:], next: i64 = -1 }

struct Unpaired {
    entry: i64, a: i64, b: i64,
    name: u8[32] = [0;32],
}

fn index_candidates(entries: const FileChange[:], blobs: const u8[:], out: Candidate[>..]&) -> bool {
    if blobs.len == 0 { return false; }
    var p = 0;
    for entry, i in entries {
        if entry.unstaged != ChangeKind.Deleted { continue; }
        let blob, ok = next_blob(blobs, p);
        if !ok { return false; }
        if blob.a < blob.b { out.push(Candidate { entry: i, a: blob.a, b: blob.b, oid: blob.oid, .. }); }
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

// gix-diff/src/rewrites/tracker.rs measures the bytes in unchanged source
// lines before hunk sliding. ByteLines includes terminators and has no
// extra empty line at EOF. The editor's gutter uses Rope line semantics.
fn shared_bytes(old: const u8[:], new: const u8[:], algorithm: diff::Algorithm) -> i64 {
    if old == new { return old.len; }
    var a: i64[>..] = [];
    var b: i64[>..] = [];
    if !index_base(old,a) || !index_document(new,b) { return -1; }
    if old.len == 0 || old[old.len-1] == '\n' { a.pop_n(1); }
    if new.len == 0 || new[new.len-1] == '\n' { b.pop_n(1); }
    var removed: bool[>..] = [];
    var added: bool[>..] = [];
    if !diff::line_masks(old,new,a,b,removed,added,algorithm) { return -1; }
    var count = old.len;
    for gone,i in removed {
        if gone { count -= a[i+1]-a[i]; }
    }
    return count;
}

fn similar(old: const u8[:], new: const u8[:], budget: i64&, algorithm: diff::Algorithm) -> bool {
    let n = max(old.len, new.len);
    if n > min(old.len, new.len) * 2 || n > budget || find(old, "\x00") >= 0 || find(new, "\x00") >= 0 {
        return false;
    }
    budget -= n;
    return 2*shared_bytes(old,new,algorithm) >= n;
}

// Both the query writer and this worker derive the same pairs from the
// immutable status listing. A failed blob lookup still allows exact moves.
fn stage_moves(data: const u8[:], blobs: const u8[:], staged: FileChange[:], algorithm: diff::Algorithm) -> i64 {
    var sources: Rewrite[>..] = [];
    var targets: Rewrite[>..] = [];
    var at = 0;
    if stage_pairs(data, sources, targets) {
        if read_blobs(sources, blobs, at) && read_blobs(targets, blobs, at) {
            var budget = 32 * 1024 * 1024;
            for &dest in targets {
                if dest.a == dest.b { continue; }
                for &src in sources {
                    if src.partner >= 0 || src.a == src.b { continue; }
                    if similar(blobs[src.a..src.b], blobs[dest.a..dest.b], budget, algorithm) {
                        src.partner = dest.entry;
                        dest.partner = src.entry;
                        break;
                    }
                }
            }
        } else { at = blobs.len; }
    }
    for dest in targets {
        if dest.partner < 0 { continue; }
        staged[dest.partner].staged = ChangeKind.None;
        staged[dest.entry].staged = ChangeKind.Renamed;
        staged[dest.entry].from = staged[dest.partner].path;
    }
    at
}

fn detect_moves(cwd: const u8[:], blobs: const u8[:], entries: FileChange[:], modes: const MoveFilter[:],
                algorithm: diff::Algorithm, encoded: bool, err: u8[>..]&) {
    if blobs.len == 0 && !encoded { return; }
    var candidates: Candidate[>..] = [];
    if blobs.len != 0 && !index_candidates(entries, blobs, candidates) { candidates.clear(); }
    if candidates.len == 0 && !encoded { return; }
    // A compact collision chain keeps one slot per deleted blob. Compare
    // the mode and bytes before accepting a match, including binary blobs.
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
    // gix includes empty files and unmatched links in its estimate, even
    // though they cannot be compared in the second pass.
    var unmatched_sources = 0;
    for entry, i in entries {
        if entry.unstaged == ChangeKind.Deleted && modes[i].mode != NO_REWRITE { unmatched_sources++; }
    }
    var unmatched_targets = 0;
    var sources = candidates.len;
    var targets: Unpaired[>..] = [];
    var pending: u8[>..] = [];
    let limit = min(budget, unix::document_limit());
    for &entry, i in entries {
        if sources <= 0 && !encoded { return; }
        if entry.unstaged != ChangeKind.Untracked || modes[i].mode == NO_REWRITE { continue; }
        // gix reports check-in errors for untracked paths even when all
        // deleted paths were paired or the index has no deleted paths.
        if sources <= 0 && modes[i].charset == 0 { continue; }
        unmatched_targets++;
        let kind = read_candidate(cwd, entry.path, modes[i], data, budget, err);
        if err.len != 0 { return; }
        if sources <= 0 || kind == NO_REWRITE { continue; }
        let slot = (data[..].hash() % (exact.len as u64)) as i64;
        var id = (exact[slot] as i64) - 1;
        var prior = -1;
        while id >= 0 {
            let src = candidates[id];
            if modes[src.entry].mode == kind && blobs[src.a..src.b] == data {
                rename(entries, src.entry, i);
                if prior < 0 { exact[slot] = (src.next + 1) as u32; }
                else { candidates[prior].next = src.next; }
                sources--;
                unmatched_sources--;
                unmatched_targets--;
                break;
            }
            prior = id;
            id = src.next;
        }
        if id < 0 && kind == REGULAR {
            // Complete the exact pass even when there are too many unmatched
            // files for similarity. Retain the same bytes we just inspected.
            if unmatched_targets > RENAME_PAIRS { continue; }
            let start = pending.len;
            if start + data.len <= limit { pending.append(data); }
            targets.push(Unpaired { entry: i, a: start, b: pending.len, .. });
        }
    }
    if unmatched_sources * unmatched_targets > RENAME_PAIRS || sources == 0 || targets.len == 0 { return; }
    // Only the unresolved sources participate in similarity checks.
    var kept = 0;
    for src in candidates {
        if modes[src.entry].mode == REGULAR && entries[src.entry].unstaged == ChangeKind.Deleted {
            candidates[kept] = src;
            kept++;
        }
    }
    if kept == 0 { return; }
    candidates.pop_n(candidates.len - kept);
    sources = kept;
    // gix takes the first acceptable source in object ID order and consumes
    // it. Ties with identical contents keep the original listing order.
    if sources > 1 {
        sort(candidates) { a, b =>
            let order = oid_order(a.oid, b.oid);
            order < 0 || (order == 0 && a.entry < b.entry)
        };
    }
    if targets.len > 1 {
        var name: u8[>..] = [];
        for &dest in targets {
            blob_name(pending[dest.a..dest.b], candidates[0].oid.len, name);
            dest.name[..name.len].copy_from(name);
        }
        sort(targets) { a, b =>
            let order = oid_order(a.name, b.name);
            order < 0 || (order == 0 && a.entry < b.entry)
        };
    }
    var compare_budget = 32 * 1024 * 1024;
    for dest in targets {
        if sources <= 0 { return; }
        if dest.a == dest.b { continue; }
        for src in candidates {
            if entries[src.entry].unstaged != ChangeKind.Deleted { continue; }
            if similar(blobs[src.a..src.b], pending[dest.a..dest.b], compare_budget, algorithm) {
                rename(entries, src.entry, dest.entry);
                sources--;
                break;
            }
        }
    }
}

fn status_index(entries: const FileChange[:], path: const u8[:], staged: bool = true) -> i64 {
    var start = 0;
    var end = entries.len;
    while start < end {
        let middle = (start + end) / 2;
        let order = path::component_order(entries[middle].path, path);
        if order < 0 { start = middle + 1; }
        else if order > 0 { end = middle; }
        else if !staged || entries[middle].staged != ChangeKind.None { return middle; }
        else { return -1; }
    }
    -1
}

// An index warning may describe a path that porcelain omitted. Re-read
// only the named, tracked regular files with a working-tree encoding.
// Leave executable bit changes intact when the cleaned bytes are equal.
fn check_tracked(root: const u8[:], tracked: const u8[:], attrs: const u8[:], at: i64,
                 config: MoveConfig, working: FileChange[>..]&, limit: i64, err: u8[>..]&) {
    if tracked.len == 0 || at >= attrs.len || err.len > 0 { return; }
    var cursor = at;
    var budget = min(unix::document_limit(),64*1024*1024);
    sort(working) { a,b => path::component_order(a.path,b.path) < 0 };
    let original = working.len;
    for row in split(tracked,'\x00') {
        let tab = find(row,"\t");
        if tab < 10 || row.len <= tab+1 { continue; }
        let name = row[tab+1..];
        let filter = move_filter(attrs,cursor,name,config);
        let result = tracked_result(root,row,tab,filter,budget,config.raw_status);
        if result == TrackedResult.Skip { continue; }
        if result == TrackedResult.Error {
            err.append(TRACKED_IO_ERROR);
            stop_at_error(working,name);
            return;
        }
        let index = status_index(working[..original],name,false);
        if index < 0 && result == TrackedResult.Changed && working.len < limit {
            working.push(FileChange { path:name, staged:ChangeKind.None, unstaged:ChangeKind.Modified, .. });
        } else if index >= 0 && result == TrackedResult.Same && !working[index].mode_changed &&
                  working[index].unstaged == ChangeKind.Modified {
            working[index].unstaged = ChangeKind.None;
        }
    }
}

fn stop_at_error(working: FileChange[:], name: const u8[:]) {
    // gix streams the index and untracked paths independently.
    // Retain earlier changes in index order. If a move lost its
    // source, its destination is still an untracked path.
    for &c in working {
        if c.unstaged == ChangeKind.Renamed {
            if oid_order(c.from,name) >= 0 {
                c.unstaged = ChangeKind.Untracked;
                c.from = "";
            }
        } else if c.unstaged != ChangeKind.Untracked && oid_order(c.path,name) >= 0 {
            c.unstaged = ChangeKind.None;
        }
    }
}

fn merged_status<F>(cwd: const u8[:], data: const u8[:], blobs: const u8[:],
                    err: u8[>..]&, attrs: const u8[:] = "", config: MoveConfig = MoveConfig {},
                    tracked: const u8[:] = "", module_error: const u8[:] = "") -> bool {
    err.clear();
    if config.invalid {
        err.append("Could not create diff-cache for similarity checks");
        return true;
    }
    var encoded = false;
    var staged: FileChange[>..] = [];
    var working: FileChange[>..] = [];
    var modes: MoveFilter[>..] = [];
    var attr_at = 0;
    let limit = unix::document_limit() / 64;
    var fits = true;
    let valid = parse_status(data) { c, meta =>
        let mode = meta.mode;
        fits = (c.staged == ChangeKind.None || staged.len < limit) &&
               (c.unstaged == ChangeKind.None || working.len < limit);
        if fits && c.staged != ChangeKind.None { staged.push(c); }
        if fits && c.unstaged != ChangeKind.None {
            working.push(c);
            if c.unstaged == ChangeKind.Untracked && mode != NO_REWRITE {
                let filter = move_filter(attrs, attr_at, c.path, config);
                if filter.charset != 0 { encoded = true; }
                modes.push(filter);
            } else { modes.push(MoveFilter { mode:mode, .. }); }
        }
        fits
    };
    if !valid || !fits { return false; }
    let used = stage_moves(data, blobs, staged, config.algorithm);
    detect_moves(cwd, blobs[used..], working, modes, config.algorithm, encoded, err);
    // A failed untracked conversion produces no working rows. A tracked
    // conversion can fail after earlier entries have been emitted.
    if err.len > 0 { working.clear(); }
    else { check_tracked(cwd,tracked,attrs,attr_at,config,working,limit,err); }
    if config.tracked_failure && err.len == 0 { err.append(TRACKED_IO_ERROR); }
    if module_error.len > 0 && err.len == 0 {
        stop_at_error(working,module_error);
        format(err,"Could not determine status for submodule at '",module_error,"'");
    }
    // The Rust provider emits a BTreeMap of worktree paths, then a second
    // one for staged-only paths. Preserve that order for initially tied rows.
    sort(staged) { a, b => path::component_order(a.path, b.path) < 0 };
    sort(working) { a, b => path::component_order(a.path, b.path) < 0 };
    for item in working {
        if item.unstaged == ChangeKind.None { continue; }
        var c = item;
        c.staged = ChangeKind.None;
        var at = status_index(staged, c.path);
        if at < 0 && c.unstaged == ChangeKind.Renamed { at = status_index(staged, c.from); }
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
