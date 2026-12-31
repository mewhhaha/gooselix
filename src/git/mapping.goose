// The .gitignore and .gitattributes files that the index can supply when
// the worktree has no copy, like the id mappings of gix-worktree.
namespace git;

import std;
import git.hash;
import git.store;
import git.odb;

struct BlobName { start: i64, end: i64, id: Id }

root struct BlobMap { text: u8[>..] = [], names: BlobName[>..] = [] }

fn clear_blobs(map: BlobMap&) { map.text.clear(); map.names.clear(); }

// Paths arrive in the order of the index.
fn add_blob(map: BlobMap&, file: const u8[:], id: Id) {
    let start = map.text.len;
    map.text.append(file);
    map.names.push(BlobName { start:start,end:map.text.len,id:id });
}

fn find_blob(map: const BlobMap&, file: const u8[:]) -> i64 {
    var low = 0;
    var high = map.names.len;
    while low < high {
        let mid = (low+high)/2;
        let name = map.names[mid];
        let order = compare_paths(map.text[name.start..name.end],file);
        if order == 0 { return mid; }
        if order < 0 { low = mid+1; } else { high = mid; }
    }
    -1
}

fn compare_paths(a: const u8[:], b: const u8[:]) -> i64 {
    for i in min(a.len,b.len) { if a[i] != b[i] { return (a[i] as i64)-(b[i] as i64); } }
    a.len-b.len
}

fn read_mapped(repo: Repo&, map: const BlobMap&, id: i64, out: u8[>..]&) -> bool {
    var blob: u8[>..] = [];
    if read_object(repo,map.names[id].id,blob) != Kind.Blob { return false; }
    out.append(blob);
    true
}
