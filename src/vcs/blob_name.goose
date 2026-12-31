// gix visits possible untracked destinations in Git object name order.
// Compute a blob name on the cleaned bytes, without re-opening the path,
// running a filter or writing an object into the user's repository.
namespace vcs;

import std;
import git.hash;

fn blob_name(data: const u8[:], oid_length: i64, out: u8[>..]&) {
    out.clear();
    var head: u8[>..] = [];
    format(head, "blob ", data.len, "\x00");
    git::hash_pair(head, data, oid_length/2, out);
}
