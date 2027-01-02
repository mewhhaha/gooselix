// Tree objects. Entries end at the first malformed one, as in gix.
namespace git;

import std;
import git.hash;
import git.odb;
import git.store;

let MODE_TYPE = 0xf000;
let MODE_TREE = 0x4000;
let MODE_FILE = 0x8000;
let MODE_LINK = 0xa000;
let MODE_COMMIT = 0xe000;

struct TreeEntry { mode: i64 = 0, name: Span = Span {}, id: Id = Id {} }

// gix treats every unknown type as a submodule.
fn entry_type(mode: i64) -> i64 {
    let kind = mode & MODE_TYPE;
    if kind == MODE_TREE || kind == MODE_FILE || kind == MODE_LINK { kind } else { MODE_COMMIT }
}

fn is_executable(mode: i64) -> bool { mode & MODE_TYPE == MODE_FILE && mode & 0x40 != 0 }

// Parse the entry at position at and move behind it.
fn next_tree_entry(data: const u8[:], at: i64&, size: i64, entry: TreeEntry&) -> bool {
    var mode = 0;
    var i = at;
    while i < data.len && data[i] != ' ' {
        let digit = data[i]-'0';
        if digit > 7 || i-at > 6 { return false; }
        mode = ((mode << 3) | digit) & 0xffff;
        i++;
    }
    let start = i+1;
    if start > data.len { return false; }
    let length = find(data[start..], "\x00");
    if length < 0 || data.len-start-length-1 < size { return false; }
    // gix keeps 040000 with its leading zero as 140000.
    entry.mode = if mode & MODE_TYPE == 0xc000 { MODE_TREE } else { mode };
    entry.name = Span { start: start, end: start+length };
    entry.id = id_at(data, start+length+1, size);
    at = start+length+1+size;
    true
}

enum Lookup { Broken, Missing, Found }

fn find_entry(data: const u8[:], name: const u8[:], size: i64, entry: TreeEntry&) -> bool {
    var at = 0;
    while next_tree_entry(data, at, size, entry) {
        if data[entry.name.start..entry.name.end] == name { return true; }
    }
    false
}

// Follow a relative path from a root tree.
fn tree_entry(repo: Repo&, tree: Id, path: const u8[:], entry: TreeEntry&) -> Lookup {
    var data: u8[>..] = [];
    entry = TreeEntry { mode: MODE_TREE, id: tree };
    for part in split(path, '/') {
        if entry.mode & MODE_TYPE != MODE_TREE { return Lookup.Missing; }
        if read_object(repo, entry.id, data) != Kind.Tree { return Lookup.Broken; }
        if !find_entry(data, part, repo.id_size, entry) { return Lookup.Missing; }
    }
    Lookup.Found
}

enum Walk { Enter, Skip, Stop }

struct TreeLevel { start: i64, at: i64, path: i64 }

let TREE_DEPTH = 4096;

// Visit all entries in the order of the index: call visit(path, mode, id)
// before the content of a tree. Its result matters only for trees, except
// that Stop ends the walk. Return false if a tree is missing or damaged.
fn tree_walk<F>(repo: Repo&, tree: Id) -> bool {
    var object: u8[>..] = [];
    // The trees from the root to the current one, one after the other.
    var data: u8[>..] = [];
    var levels: TreeLevel[>..] = [];
    var path: u8[>..] = [];
    if read_object(repo, tree, object) != Kind.Tree { return false; }
    data.append(object);
    levels.push(TreeLevel { start: 0, at: 0, path: 0 });
    var entry = TreeEntry {};
    while levels.len > 0 {
        let level = levels[levels.len-1];
        var at = 0;
        path.pop_n(path.len-level.path);
        if !next_tree_entry(data[level.at..], at, repo.id_size, entry) {
            if level.at < data.len { return false; }
            data.pop_n(data.len-level.start);
            let _ = levels.pop();
            continue;
        }
        path.append(data[level.at+entry.name.start..level.at+entry.name.end]);
        levels[levels.len-1].at += at;
        let next = F(path[..], entry.mode, entry.id);
        if next == Walk.Stop { return true; }
        if entry.mode & MODE_TYPE != MODE_TREE || next == Walk.Skip { continue; }
        if levels.len == TREE_DEPTH || read_object(repo, entry.id, object) != Kind.Tree { return false; }
        path.push('/');
        levels.push(TreeLevel { start: data.len, at: data.len, path: path.len });
        data.append(object);
    }
    true
}
