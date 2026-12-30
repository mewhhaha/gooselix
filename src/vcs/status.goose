// helix-vcs/src/status.rs. Decode Git's NUL-delimited status directly so file
// names containing tabs, arrows, line breaks and non-ASCII bytes survive.
namespace vcs;

import std;
import os;
import stdx.path;
import stdx.fs;
import platform.linux;
import vcs.diff;
import vcs.rewrites;
import vcs.blob_name;
import vcs.attributes;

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

struct StatusMeta {
    mode: u8 = NO_REWRITE, oid: const u8[:] = "",
    head_mode: u8 = NO_REWRITE, head_oid: const u8[:] = "",
    marker: i64 = -1,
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
            if !F(FileChange { path: row[2..], staged: none, unstaged: ChangeKind.Untracked, .. },
                  StatusMeta { mode: REGULAR, .. }) { break; }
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
        if y == 'A' { unstaged = ChangeKind.Untracked; }
        let change = FileChange { path: path, from: original, staged: staged, unstaged: unstaged, .. };
        let source_mode = if unstaged == ChangeKind.Untracked { NO_REWRITE } else { mode };
        let meta = StatusMeta { mode: source_mode, oid: fields[7], head_mode: entry_mode(fields[3]),
                                head_oid: fields[6], marker: marker };
        if !F(change, meta) { break; }
    }
    true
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
fn index_queries(data: const u8[:], out: u8[>..]&, names: bool = false) -> bool {
    out.clear();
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
    if !valid || !sources || !destinations || !usable { out.pop_n(out.len - stage_len); }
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

let AUTO_TEXT: u8 = 3;
let FORCED_TEXT: u8 = 4;
let MOVE_ATTRIBUTES: const u8[:] = "check-attr\x00-z\x00--stdin\x00text\x00crlf\x00eol";

// check-attr --stdin emits triples in query order. Consume only one
// destination at a time, keeping this independent of the total row count.
fn move_text_mode(attrs: const u8[:], at: i64&, name: const u8[:], auto_crlf: bool) -> u8 {
    var text = Text.Default;
    var eol = false;
    for i in 3 {
        if at >= attrs.len { break; }
        var values: const u8[:][..3] = [];
        for part in 3 {
            let size = find(attrs[at..], "\x00");
            if size < 0 { at = attrs.len; return REGULAR; }
            values.push(attrs[at..at + size]);
            at += size + 1;
        }
        if values[0] != name { at = attrs.len; return REGULAR; }
        if values[1] == "text" || (values[1] == "crlf" && text == Text.Default) {
            text = text_attr(values[2]);
        }
        if values[1] == "eol" { eol = values[2] == "lf" || values[2] == "crlf"; }
    }
    if text == Text.Binary { return REGULAR; }
    if text == Text.Auto { return AUTO_TEXT; }
    if text == Text.Enabled || text == Text.Input || eol { return FORCED_TEXT; }
    if auto_crlf { return AUTO_TEXT; }
    REGULAR
}

fn clean_crlf(data: u8[>..]&, mode: u8) {
    if (mode != AUTO_TEXT && mode != FORCED_TEXT) || find(data, "\r\n") < 0 { return; }
    if mode == AUTO_TEXT {
        var printable = 0;
        var controls = 0;
        for c, i in data {
            if c == 0 || (c == '\r' && (i + 1 == data.len || data[i + 1] != '\n')) { return; }
            if c == '\r' || c == '\n' { continue; }
            if (c < 32 && c != '\t' && c != 8 && c != 12 && c != 27) || c == 127 { controls++; }
            else { printable++; }
        }
        if printable / 128 < controls { return; }
    }
    var cursor = 0;
    for c, i in data {
        if c == '\r' && i + 1 < data.len && data[i + 1] == '\n' { continue; }
        data[cursor] = c;
        cursor++;
    }
    data.pop_n(data.len - cursor);
}

fn read_candidate(cwd: const u8[:], name: const u8[:], mode: u8, out: u8[>..]&, budget: i64&) -> u8 {
    var file: u8[>..] = [];
    path::join(cwd, name, file);
    let meta = path::metadata(file, false);
    if !meta.exists || meta.size <= 0 || meta.size > budget || meta.size > unix::document_limit() {
        return NO_REWRITE;
    }
    out.clear();
    if (meta.mode & 0xf000) == 0xa000 {
        // The blob of a symlink is the link text itself. Never follow it.
        var link: u8[4096] = [0;4096];
        let n = unix::hx_readlink(file, link[..]);
        if n <= 0 || n >= link.len || n > budget { return NO_REWRITE; }
        out.append(link[..n]);
        budget -= n;
        return LINK;
    }
    if !path::regular(meta) || !disk::read(file, meta, out) || out.len > budget || out.len == 0 {
        return NO_REWRITE;
    }
    budget -= out.len;
    clean_crlf(out, mode);
    REGULAR
}

struct MoveConfig {
    auto_crlf: bool = false,
    algorithm: diff::Algorithm = diff::Algorithm.Myers,
}

let MOVE_CONFIG: const u8[:] = "config\x00-z\x00--get-regexp\x00^(core\\.autocrlf|diff\\.algorithm)$";

fn move_config(values: const u8[:]) -> MoveConfig {
    var config = MoveConfig {};
    for entry in split(values,0) {
        let key,value,ok = split_once(entry,'\n');
        if !ok { continue; }
        if key == "core.autocrlf" { config.auto_crlf = value == "input" || autocrlf_enabled(value); }
        if key != "diff.algorithm" { continue; }
        var name: u8[..9] = [];
        name.append(value[..min(value.len,name.cap)]);
        to_lower(name);
        if name == "myers" || name == "default" { config.algorithm = diff::Algorithm.Myers; }
        else if name == "minimal" { config.algorithm = diff::Algorithm.Minimal; }
        else { config.algorithm = diff::Algorithm.Histogram; }
    }
    config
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

fn detect_moves(cwd: const u8[:], blobs: const u8[:], entries: FileChange[:], modes: const u8[:],
                algorithm: diff::Algorithm) {
    if blobs.len == 0 { return; }
    var candidates: Candidate[>..] = [];
    if !index_candidates(entries, blobs, candidates) || candidates.len == 0 { return; }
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
        if entry.unstaged == ChangeKind.Deleted && modes[i] != NO_REWRITE { unmatched_sources++; }
    }
    var unmatched_targets = 0;
    var sources = candidates.len;
    var targets: Unpaired[>..] = [];
    var pending: u8[>..] = [];
    let limit = min(budget, unix::document_limit());
    for &entry, i in entries {
        if sources <= 0 { return; }
        if entry.unstaged != ChangeKind.Untracked || modes[i] == NO_REWRITE { continue; }
        unmatched_targets++;
        let kind = read_candidate(cwd, entry.path, modes[i], data, budget);
        if kind == NO_REWRITE { continue; }
        let slot = (data[..].hash() % (exact.len as u64)) as i64;
        var id = (exact[slot] as i64) - 1;
        var prior = -1;
        while id >= 0 {
            let src = candidates[id];
            if modes[src.entry] == kind && blobs[src.a..src.b] == data {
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
        if modes[src.entry] == REGULAR && entries[src.entry].unstaged == ChangeKind.Deleted {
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

fn staged_index(entries: const FileChange[:], path: const u8[:]) -> i64 {
    var start = 0;
    var end = entries.len;
    while start < end {
        let middle = (start + end) / 2;
        let order = path::component_order(entries[middle].path, path);
        if order < 0 { start = middle + 1; }
        else if order > 0 { end = middle; }
        else if entries[middle].staged != ChangeKind.None { return middle; }
        else { return -1; }
    }
    -1
}

fn merged_status<F>(cwd: const u8[:], data: const u8[:], blobs: const u8[:],
                    attrs: const u8[:] = "", config: MoveConfig = MoveConfig {}) -> bool {
    var staged: FileChange[>..] = [];
    var working: FileChange[>..] = [];
    var modes: u8[>..] = [];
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
                modes.push(move_text_mode(attrs, attr_at, c.path, config.auto_crlf));
            } else { modes.push(mode); }
        }
        fits
    };
    if !valid || !fits { return false; }
    let used = stage_moves(data, blobs, staged, config.algorithm);
    detect_moves(cwd, blobs[used..], working, modes, config.algorithm);
    // The Rust provider emits a BTreeMap of worktree paths, then a second
    // one for staged-only paths. Preserve that order for initially tied rows.
    sort(staged) { a, b => path::component_order(a.path, b.path) < 0 };
    sort(working) { a, b => path::component_order(a.path, b.path) < 0 };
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
