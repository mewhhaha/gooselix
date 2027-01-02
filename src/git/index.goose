// The index file, versions 2 to 4, as gix-index 0.51 decodes it: entries,
// split indexes and the extensions that change their meaning.
namespace git;

import std;
import binary;
import platform.linux;
import stdx.bytes;
import stdx.path;
import git.config;
import git.files;
import git.hash;
import git.store;

let ENTRY_ASSUME_VALID = 1 << 15;
let ENTRY_EXTENDED = 1 << 14;
let ENTRY_INTENT_TO_ADD = 1 << 29;
let ENTRY_SKIP_WORKTREE = 1 << 30;

// No file has a longer name. In version 4 a few bytes repeat a whole path.
let PATH_LIMIT = 4096;

struct IndexTime { seconds: u32 = 0, nanoseconds: u32 = 0 }

struct IndexEntry {
    path: Span = Span {},
    id: Id = Id {},
    mode: i64 = 0,
    flags: i64 = 0,
    ctime: IndexTime = IndexTime {},
    mtime: IndexTime = IndexTime {},
    device: u32 = 0,
    inode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    size: u32 = 0,
}

root struct Index {
    entries: IndexEntry[>..] = [],
    paths: u8[>..] = [],
    // The time of the file in nanoseconds. Entries as new as this could
    // have changed again without a trace.
    mtime: i64 = 0,
    // Directories outside a sparse checkout can be single entries.
    sparse: bool = false,
    // The tree that the entries would write, if the file still knows it.
    has_tree: bool = false,
    tree: Id = Id {},
    data: u8[>..] = [],
}

fn entry_path(index: const Index&, entry: IndexEntry) -> const u8[:] { index.paths[entry.path.start..entry.path.end] }
fn entry_stage(entry: IndexEntry) -> i64 { (entry.flags >> 12) & 3 }

fn index_time(data: const u8[:], at: i64) -> IndexTime {
    IndexTime { seconds: binary::u32be(data, at), nanoseconds: binary::u32be(data, at+4) }
}

// A number in the encoding of delta distances.
fn path_number(data: const u8[:], at: i64&) -> i64 {
    var value = 0;
    while at < data.len && value >> 48 == 0 {
        let c = data[at] as i64;
        at++;
        value = (value << 7) | (c & 127);
        if c & 128 == 0 { return value; }
        value++;
    }
    -1
}

// Every search in the index relies on the order of its entries. The changes
// of a split index start with those that replace an entry and have no path.
fn follows_last(index: const Index&, path: Span, flags: i64) -> bool {
    if index.entries.len == 0 { return true; }
    let last = index.entries[index.entries.len-1];
    let order = bytes::compare(entry_path(index, last), index.paths[path.start..path.end]);
    order < 0 || (order == 0 && (path.start == path.end || entry_stage(last) <= (flags >> 12) & 3))
}

// Append the entry at position at. Version 4 replaces the end of the
// previous path instead of storing the whole path. A path with NUL would
// not name a file.
fn read_entry(index: Index&, data: const u8[:], at: i64&, size: i64, version: i64) -> bool {
    let start = at;
    if data.len-start < 42+size { return false; }
    let head = data[start..start+42+size];
    var flags = binary::u16be(head, 40+size) as i64;
    at += head.len;
    let length = flags & 0xfff;
    flags &= 0xf000;
    if flags & ENTRY_EXTENDED != 0 {
        if data.len-at < 2 { return false; }
        let extended = binary::u16be(data, at) as i64;
        if extended & 0x9fff != 0 { return false; }
        flags |= extended << 16;
        at += 2;
    }
    let from = index.paths.len;
    if version == 4 {
        let strip = path_number(data, at);
        if strip < 0 { return false; }
        if index.entries.len > 0 {
            let previous = index.entries[index.entries.len-1].path;
            if strip > previous.end-previous.start ||
               previous.end-previous.start > unix::document_limit()-from-data.len { return false; }
            index.paths.append(index.paths[previous.start..previous.end-strip]);
        }
    }
    if version == 4 || length == 0xfff {
        let end = bytes::next(data, at, 0);
        if end == data.len { return false; }
        index.paths.append(data[at..end]);
        at = end+1;
    } else {
        if data.len-at < length || bytes::next(data[..at+length], at, 0) < at+length { return false; }
        index.paths.append(data[at..at+length]);
        at += length+1;
    }
    // One to eight NUL bytes align the next entry.
    if version != 4 { at = start+((at-start+7) & ~7); }
    let path = Span { start: from, end: index.paths.len };
    if at > data.len || path.end-from > PATH_LIMIT || !follows_last(index, path, flags) { return false; }
    index.entries.push(IndexEntry {
        path: path,
        id: id_at(head, 40, size),
        // Only the bits of the modes that Git writes.
        mode: (binary::u32be(head, 24) as i64) & 0xe1ed,
        flags: flags,
        ctime: index_time(head, 0),
        mtime: index_time(head, 8),
        device: binary::u32be(head, 16),
        inode: binary::u32be(head, 20),
        uid: binary::u32be(head, 28),
        gid: binary::u32be(head, 32),
        size: binary::u32be(head, 36),
    });
    true
}

// An EWAH bitmap: runs of equal words, each followed by literal words.
// Call F with the position of every set bit until it returns false.
fn each_bit<F>(data: const u8[:], at: i64&) -> bool {
    if data.len-at < 12 { return false; }
    let bits = binary::u32be(data, at) as i64;
    let words = binary::u32be(data, at+4) as i64;
    var i = at+8;
    let end = i+words*8;
    if end+4 > data.len { return false; }
    at = end+4;
    var position = 0;
    while i < end {
        let word = binary::u64be(data, i);
        i += 8;
        let run = (((word >> 1) & 0xffffffff) as i64)*64;
        if run > bits-position { return false; }
        if word & 1 != 0 { for bit in position..position+run { if !F(bit) { return false; } } }
        position += run;
        let literals = (word >> 33) as i64;
        if literals > (end-i)/8 { return false; }
        for _ in literals {
            let set = binary::u64be(data, i);
            i += 8;
            let count = min(bits-position, 64);
            if count == 0 || (count < 64 && set >> count != 0) { return false; }
            for bit in count { if (set >> bit) & 1 != 0 && !F(position+bit) { return false; } }
            position += count;
        }
    }
    true
}

// The root of the tree cache: an empty path, the number of entries, or -1
// after a change, and the number of subtrees.
fn read_tree_cache(index: Index&, data: const u8[:], size: i64) {
    let line = find(data, "\n");
    if !starts_with(data, "\0") || line < 0 { return; }
    let count, ok = parse_int(data[1..max(find(data, " "), 1)]);
    if !ok || count != index.entries.len || data.len-line-1 < size { return; }
    index.has_tree = true;
    index.tree = id_at(data, line+1, size);
}

// Extensions follow the entries. link receives the reference to a shared
// index. Unknown ones matter only if their name is in lower case.
fn read_extensions(index: Index&, data: const u8[:], size: i64, link: Span&) -> bool {
    var at = 0;
    while data.len-at >= 8+size {
        let name = data[at..at+4];
        let length = binary::u32be(data, at+4) as i64;
        at += 8;
        if length > data.len-size-at { return false; }
        let content = data[at..at+length];
        if name == "TREE" { read_tree_cache(index, content, size); }
        else if name == "link" { link = Span { start: at, end: at+length }; }
        else if name == "sdir" && length == 0 { index.sparse = true; }
        else if name[0] >= 'a' && name[0] <= 'z' { return false; }
        at += length;
    }
    data.len-at == size
}

// The file ends with the hash of the bytes before it, or with zeros if
// index.skipHash was set while writing.
fn valid_checksum(data: const u8[:], size: i64) -> bool {
    let end = data.len-size;
    if null_id(id_at(data, end, size)) { return true; }
    var hash: u8[>..] = [];
    hash_pair("", data[..end], size, hash);
    hash[..] == data[end..]
}

// Append the entries of one file. Return their link to a shared index.
fn read_index_file(index: Index&, name: const u8[:], size: i64, checked: bool, link: u8[>..]&) -> i64 {
    index.data.clear();
    let status = read_all(name, index.data);
    if status < 0 { return status; }
    let data = index.data[..];
    if data.len < 12+size || data[..4] != "DIRC" { return unix::EIO; }
    let version = binary::u32be(data, 4) as i64;
    let count = binary::u32be(data, 8) as i64;
    if version < 2 || version > 4 || count > data.len/42 ||
       count > unix::document_limit()/bytes_of([IndexEntry {}]).len { return unix::EIO; }
    if checked && !valid_checksum(data, size) { return unix::EIO; }
    var at = 12;
    for _ in count { if !read_entry(index, data[..data.len-size], at, size, version) { return unix::EIO; } }
    var found = Span {};
    if !read_extensions(index, data[at..], size, found) { return unix::EIO; }
    link.append(data[at+found.start..at+found.end]);
    0
}

// A split index names a shared one and stores what changed since: which
// shared entries to replace, which to delete, and the added ones.
fn join_split(index: Index&, changes: Index&, link: const u8[:], size: i64) -> bool {
    var at = size;
    var used = 0;
    let shared = index.entries.len;
    if link.len == size { return true; }
    var second = at;
    // The replacements come second in the link and first in effect.
    let valid = each_bit(link, second) { bit => bit < shared };
    if !valid { return false; }
    var deleted: u64[>..] = [];
    deleted.resize(shared/64+1, 0);
    let marked = each_bit(link, at) { bit =>
        if bit < shared { deleted[bit/64] |= (1 as u64) << (bit%64); }
        bit < shared
    };
    if !marked { return false; }
    let replaced = each_bit(link, at) { bit =>
        if bit >= shared || used == changes.entries.len { return false; }
        var entry = changes.entries[used];
        let old = index.entries[bit].path;
        if entry.path.start != entry.path.end || old.start == old.end { return false; }
        entry.path = old;
        index.entries[bit] = entry;
        used++;
        true
    };
    if !replaced || at != link.len { return false; }
    var kept = 0;
    for i in shared {
        if deleted[i/64] >> (i%64) & 1 != 0 { continue; }
        index.entries[kept] = index.entries[i];
        kept++;
    }
    index.entries.pop_n(shared-kept);
    for added in changes.entries[used..] {
        var entry = added;
        let start = index.paths.len;
        index.paths.append(entry_path(changes, added));
        entry.path = Span { start: start, end: index.paths.len };
        index.entries.push(entry);
    }
    let paths = index.paths[..];
    sort(index.entries) { a, b =>
        let order = bytes::compare(paths[a.path.start..a.path.end], paths[b.path.start..b.path.end]);
        order < 0 || (order == 0 && entry_stage(a) < entry_stage(b))
    };
    true
}

// Read the index of a repository. Return unix::ENOENT without one, or another
// error if it is damaged.
fn read_index(repo: Repo&, config: const Config&, index: Index&) -> i64 {
    var name: u8[>..] = [];
    path::join(repo.git_dir, "index", name);
    index.entries.clear();
    index.paths.clear();
    index.has_tree = false;
    index.sparse = false;
    // A time from before the read can only cause more comparisons.
    index.mtime = path::metadata(name).mtime;
    let checked = !config_flag(config, "index.skipHash", false);
    var link: u8[>..] = [];
    let status = read_index_file(index, name, repo.id_size, checked, link);
    if status < 0 || link.len == 0 { return status; }
    if link.len < repo.id_size { return unix::EIO; }

    var changes = Index {};
    changes.entries.append(index.entries);
    changes.paths.append(index.paths);
    index.entries.clear();
    index.paths.clear();
    index.has_tree = false;
    name.clear();
    path::join(repo.git_dir, "sharedindex.", name);
    write_id(name, id_at(link, 0, repo.id_size), repo.id_size);
    var none: u8[>..] = [];
    let shared = read_index_file(index, name, repo.id_size, checked, none);
    index.has_tree = false;
    if shared < 0 || index.data[index.data.len-repo.id_size..] != link[..repo.id_size] { return unix::EIO; }
    if join_split(index, changes, link, repo.id_size) { 0 } else { unix::EIO }
}
