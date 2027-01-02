// Commits and tags: only the headers that lead to a tree.
namespace git;

import std;
import git.hash;
import git.odb;
import git.store;

// The value of a header that has to be the first line, such as "tree".
fn header_id(data: const u8[:], name: const u8[:], size: i64) -> Id, bool {
    let end = find(data, "\n");
    if end != name.len+1+size*2 || !starts_with(data, name) || data[name.len] != ' ' { return Id {}, false; }
    let id, ok = parse_id(data[name.len+1..end], size);
    return id, ok;
}

// Peel tags until a commit. id becomes its name and tree its root tree.
// data is a buffer for the objects on the way.
fn commit_tree(repo: Repo&, id: Id&, data: u8[>..]&) -> Id, bool {
    // A name is the hash of its content, so tags cannot form a cycle in a
    // sound repository. The limit ends the search in a damaged one.
    for _ in 1024 {
        let kind = read_object(repo, id, data);
        if kind == Kind.Commit { let tree, ok = header_id(data, "tree", repo.id_size); return tree, ok; }
        if kind != Kind.Tag { break; }
        let target, ok = header_id(data, "object", repo.id_size);
        if !ok { break; }
        id = target;
    }
    return Id {}, false;
}
