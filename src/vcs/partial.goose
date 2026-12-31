// helix-vcs/src/git.rs status() iterates HEAD -> index independently of
// the worktree. A bare working-tree-encoding attribute can make porcelain
// abort before printing any rows. Recover both streams using Git plumbing.
namespace vcs;

import std;
import platform.linux;
import stdx.path;
import vcs.rewrites;

let STAGED_LIST: const u8[:] =
    "diff\x00--cached\x00--raw\x00--no-abbrev\x00-z\x00--no-renames\x00--no-ext-diff\x00--no-textconv\x00--ignore-submodules=dirty";
let WORKTREE_LIST: const u8[:] =
    "ls-files\x00--modified\x00--deleted\x00--others\x00--exclude-standard\x00--stage\x00-t\x00-z";
// Porcelain validates presentation options that the Git library ignores.
// Read the same two comparisons separately if a setting prevents status.
let RAW_INDEX: const u8[:] =
    "diff-index\x00--cached\x00--raw\x00--no-abbrev\x00-z\x00--no-renames\x00--no-ext-diff\x00--no-textconv\x00--ignore-submodules=dirty\x00--ita-invisible-in-index";
let RAW_WORKTREE: const u8[:] =
    "diff-files\x00--raw\x00--no-abbrev\x00-z\x00--no-renames\x00--no-ext-diff\x00--no-textconv\x00--ignore-submodules=dirty\x00--ita-invisible-in-index\x00--";
let RAW_OTHERS: const u8[:] = "ls-files\x00--others\x00--exclude-standard\x00-z";
let TRACKED_IO_ERROR: const u8[:] = "IO error while writing blob or reading file metadata or changing filetype";

// --raw -z emits a colon header, then the path, both NUL terminated.
// Rebuild porcelain records for the normal merge and rename detector.
fn raw_changes(rows: const u8[:], listing: u8[>..]&, staged: bool, root: const u8[:] = "") -> bool {
    var p = 0;
    var conflict = -1;
    var conflict_end = 0;
    while p < rows.len {
        let n = find(rows[p..],"\x00");
        if n < 2 || rows[p] != ':' { return false; }
        let fields = split(rows[p+1..p+n],' ');
        if fields.len != 5 || fields[0].len != 6 || fields[1].len != 6 ||
           !valid_oid(fields[2]) || !valid_oid(fields[3]) || fields[4].len != 1 { return false; }
        p += n+1;
        let size = find(rows[p..],"\x00");
        if size <= 0 || size+192 > unix::document_limit()-listing.len { return false; }
        let name = rows[p..p+size];
        p += size+1;
        if !staged {
            // diff-index already emitted the unmerged record. diff-files
            // can also emit a second comparison against the same path.
            if fields[4] == "U" { conflict = p-size-1; conflict_end = p-1; continue; }
            if conflict >= 0 && rows[conflict..conflict_end] == name { continue; }
            conflict = -1;
            format(listing,"1 .",fields[4]," N... ",fields[0]," ",fields[0]," ",fields[1]," ",
                   fields[2]," ",fields[2]," ",name,"\x00");
        } else if fields[4] == "U" {
            // With no 'ours' file, the directory walk wins if a copy
            // remains on disk. A removed copy stays a conflict.
            if fields[0] == "000000" && root.len > 0 {
                var file: u8[>..] = [];
                path::join(root,name,file);
                if path::metadata(file,false).exists {
                    format(listing,"u DU N... 100644 000000 100644 100644 0 0 0 ",name,"\x00");
                    continue;
                }
            }
            format(listing,"u UU N... 100644 100644 100644 100644 0 0 0 ",name,"\x00");
        } else {
            format(listing,"1 ",fields[4],". N... ",fields[0]," ",fields[1]," ",fields[1]," ",
                   fields[2]," ",fields[3]," ",name,"\x00");
        }
    }
    true
}

fn raw_others(rows: const u8[:], listing: u8[>..]&) -> bool {
    if rows.len > 0 && rows[rows.len-1] != 0 { return false; }
    for name in split(rows,0) {
        if name.len == 0 { continue; }
        if name.len+3 > unix::document_limit()-listing.len { return false; }
        format(listing,"? ",name,"\x00");
    }
    true
}

// ls-files emits untracked paths first, then tagged stage records up
// to the conversion error. Discard unchanged entries as each block
// arrives. Git marks a deleted entry both removed (R) and changed (C).
fn partial_worktree(input: u8[>..]&, listing: u8[>..]&, removed: i64&) -> bool {
    var start = 0;
    while start < input.len {
        let n = find(input[start..],"\x00");
        if n < 0 { break; }
        let row = input[start..start+n];
        start += n+1;
        if row.len < 3 || row[1] != ' ' { continue; }
        if row[0] == '?' {
            if n+1 > unix::document_limit()-listing.len { return false; }
            format(listing,row,"\x00");
            continue;
        }
        if row[0] != 'C' && row[0] != 'R' { continue; }
        let tab = find(row,"\t");
        if tab < 12 || row[tab-2..tab] != " 0" || row[8] != ' ' || !valid_oid(row[9..tab-2]) { continue; }
        let name = row[tab+1..];
        if name.len == 0 { continue; }
        if removed >= 0 && row[0] == 'C' && listing[removed..listing.len-1] == name { continue; }
        if name.len+192 > unix::document_limit()-listing.len { return false; }
        let mode = row[2..8];
        let oid = row[9..tab-2];
        let gone = row[0] == 'R';
        format(listing,if gone { "1 .D N... " } else { "1 .M N... " },mode," ",mode," ",
               if gone { "000000" } else { mode }," ",oid," ",oid," ");
        removed = if gone { listing.len } else { -1 };
        format(listing,name,"\x00");
    }
    if start > 0 {
        input[..input.len-start].move_from(input[start..]);
        input.pop_n(start);
    }
    true
}
