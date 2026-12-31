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

// The worker consumes attributes in untracked, warned, modified order.
// Porcelain already skips unchanged regular files. Its raw fallback
// reports timestamp-only changes as well, so recheck all modified paths
// in that case, using the same byte and file-count limits.
fn encoded_queries(modified: const u8[:], attrs: const u8[:], config: const MoveConfig&,
                   keep: u8[>..]&, args: u8[>..]&) {
    var at = 0;
    var encoded: u8[>..] = [];
    for name in split(modified,'\x00') {
        if name.len == 0 { continue; }
        let start = at;
        let filter = move_filter(attrs,at,name,config);
        if config.raw_status || filter.charset != 0 {
            if args.len == 0 { args.append("ls-files\x00--stage\x00--debug\x00-z\x00--"); }
            format(args,"\x00",name);
            encoded.append(attrs[start..at]);
        }
    }
    keep.append(attrs[at..]);
    keep.append(encoded);
}

// In --debug output the five stat lines follow each NUL-terminated
// name. Check their labels before using the size, as Git may change
// the debug format. The optional fourth header field in our worker
// record is this size. File names still start after the first tab.
fn sized_entries(data: const u8[:], tracked: u8[>..]&) {
    var p = 0;
    let labels = ["  ctime: ", "  mtime: ", "  dev: ", "  uid: ", "  size: "];
    while p < data.len {
        let n = find(data[p..],"\x00");
        if n <= 0 { return; }
        let row = data[p..p+n];
        p += n+1;
        var size = -1;
        for label, i in labels {
            let end = find(data[p..],"\n");
            if end < label.len || !starts_with(data[p..],label) { return; }
            if i == 4 {
                let info = data[p+label.len..p+end];
                let flags = find(info,"\tflags: ");
                if flags < 1 { return; }
                let bytes, ok = parse_int(info[..flags]);
                if !ok || bytes < 0 || bytes > 4294967295 { return; }
                size = bytes;
            }
            p += end+1;
        }
        let name = tracked_name(row);
        if name.len == 0 || name.len >= 4096 { continue; }
        if tracked.len+n+12 > 1024*1024 { return; }
        let tab = row.len-name.len-1;
        format(tracked,row[..tab]," ",size,row[tab..],"\x00");
    }
}

fn tracked_queries(tracked: const u8[:], out: u8[>..]&) {
    for row in split(tracked,'\x00') {
        let tab = find(row,"\t");
        if tab > 0 { format(out,row[tab+1..],"\x00"); }
    }
}

enum TrackedResult { Skip, Same, Changed, Error }

fn tracked_result(root: const u8[:], row: const u8[:], tab: i64, filter: MoveFilter,
                  budget: i64&, raw: bool = false) -> TrackedResult {
    if !raw && filter.charset == 0 { return TrackedResult.Skip; }
    let path_name = row[tab+1..];
    let header = find(row[7..tab]," ");
    if header < 0 { return TrackedResult.Skip; }
    let oid = row[7..7+header];
    var file: u8[>..] = [];
    path::join(root,path_name,file);
    let meta = path::metadata(file,false);
    if !path::regular(meta) || meta.size > budget { return TrackedResult.Skip; }
    // gix_status::FastEq skips reads for unequal lengths, except for
    // nonempty index blobs with a stat size of zero (racy timestamps).
    let size_at = 7+header+3;
    if size_at < tab {
        let size, ok = parse_int(row[size_at..tab]);
        if !ok || (size != meta.size && (size != 0 || empty_blob(oid))) { return TrackedResult.Skip; }
    }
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
    TrackedResult.Same
}
