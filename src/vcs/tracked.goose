// helix-vcs/src/git.rs. Git can return success with an encoding warning
// even when it skipped a tracked worktree change. Verify the affected
// paths using the same check-in conversions as worktree renames.
namespace vcs;

import std;
import stdx.path;
import stdx.fs;
import platform.linux;
import vcs.rewrites;
import vcs.blob_name;
import vcs.clean;

// Diagnostics are hints only. Get both names and object IDs from the
// NUL-delimited index, never use a diagnostic as an argument or path.
// Binary search the suffixes after quotes so a long warning list does
// not require scanning all of stderr for every entry in a large index.
fn mentioned(warnings: const u8[:], quotes: const i64[:], name: const u8[:]) -> bool {
    var lo = 0;
    var hi = quotes.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let tail = warnings[quotes[mid]..];
        let n = name.len+1;
        var order = oid_order(tail[..min(name.len,tail.len)],name);
        if order == 0 {
            if tail.len < n { order = -1; }
            else { order = (tail[name.len] as i64) - '\''; }
        }
        if order == 0 { return true; }
        if order < 0 { lo = mid+1; } else { hi = mid; }
    }
    false
}

fn warned_quotes(warnings: const u8[:], quotes: i64[>..]&) -> bool {
    quotes.clear();
    for ch, i in warnings {
        if ch == '\'' {
            if quotes.len >= 4096 { return false; }
            quotes.push(i + 1);
        }
    }
    if quotes.len < 2 { return false; }
    sort(quotes) { a, b =>
        oid_order(warnings[a..min(a+4096,warnings.len)], warnings[b..min(b+4096,warnings.len)]) < 0
    };
    true
}

fn tracked_name(row: const u8[:]) -> const u8[:] {
    if !starts_with(row,"100644 ") && !starts_with(row,"100755 ") { return ""; }
    let tab = find(row,"\t");
    if tab < 10 || row[tab-2..tab] != " 0" || !valid_oid(row[7..tab-2]) { return ""; }
    row[tab+1..]
}

// Consume complete records as Git returns them. A warning in a repository
// with a large index must not retain that entire index in the editor.
fn warned_entries(index: u8[>..]&, warnings: const u8[:], quotes: const i64[:], tracked: u8[>..]&) {
    var start = 0;
    while start < index.len {
        let n = find(index[start..],"\x00");
        if n < 0 { break; }
        let row = index[start..start+n];
        start += n+1;
        if tracked.len+n+1 > 1024*1024 { continue; }
        let name = tracked_name(row);
        if name.len == 0 || name.len >= 4096 || !mentioned(warnings,quotes,name) { continue; }
        format(tracked,row,"\x00");
    }
    if start > 0 {
        index[..index.len-start].move_from(index[start..]);
        index.pop_n(start);
    }
}

fn tracked_queries(tracked: const u8[:], out: u8[>..]&) {
    for row in split(tracked,'\x00') {
        let tab = find(row,"\t");
        if tab > 0 { format(out,row[tab+1..],"\x00"); }
    }
}

enum TrackedResult { Skip, Same, Changed, Error }

fn tracked_result(root: const u8[:], path_name: const u8[:], oid: const u8[:], executable: bool,
                  filter: MoveFilter,
                  budget: i64&) -> TrackedResult {
    if filter.charset == 0 { return TrackedResult.Skip; }
    var file: u8[>..] = [];
    path::join(root,path_name,file);
    let meta = path::metadata(file,false);
    if !path::regular(meta) || meta.size > budget { return TrackedResult.Skip; }
    var actual: u8[>..] = [];
    if !path::physical(file,actual) || actual != file { return TrackedResult.Skip; }
    var bytes: u8[>..] = [];
    if !disk::read(file,meta,bytes) || bytes.len > budget { return TrackedResult.Skip; }
    budget -= bytes.len;
    var err: u8[>..] = [];
    if !clean_candidate(bytes,filter,unix::document_limit(),err) {
        return if err.len > 0 { TrackedResult.Error } else { TrackedResult.Skip };
    }
    var id: u8[>..] = [];
    blob_name(bytes,oid.len,id);
    let hex = "0123456789abcdef";
    for b,i in id {
        if hex[b>>4] != oid[2*i] || hex[b&15] != oid[2*i+1] { return TrackedResult.Changed; }
    }
    if ((meta.mode&64) != 0) != executable { return TrackedResult.Skip; }
    TrackedResult.Same
}
