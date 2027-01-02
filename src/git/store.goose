// The files, tables and buffers of one open repository. Everything here
// is a cache of immutable objects; no lock is taken and nothing written.
namespace git;

import std;
import platform.linux;
import git.hash;
import git.inflate;

// Missing means that no copy exists, Broken that the copy is damaged or
// could not be read.
enum Kind { Missing, Broken, Commit, Tree, Blob, Tag }

fn is_object(kind: Kind) -> bool { kind != Kind.Missing && kind != Kind.Broken }

struct Span { start: i64 = 0, end: i64 = 0 }

enum IndexFormat { V1, V2, Multi }

// A file is opened on first use. Broken indexes are skipped.
struct StoreFile {
    path: Span,
    fd: i64 = -1,
    size: i64 = 0,
    used: i64 = 0,
    ready: bool = false,
    broken: bool = false,
}

struct PackIndex {
    file: StoreFile,
    format: IndexFormat = IndexFormat.V1,
    count: i64 = 0,
    fan: i64 = 0,
    names: i64 = 0,
    offsets: i64 = 0,
    large: i64 = 0,
    large_count: i64 = 0,
    pack: i64 = 0,
    pack_count: i64 = 1,
}

struct Link { pack: i64, offset: i64, delta: Span }

struct Cached { pack: i64 = -1, offset: i64 = 0, data: Span = Span {} }
let CACHED_TREES = 4096;
let TREE_CACHE_LIMIT = 32 << 20;

root struct Repo {
    git_dir: u8[>..] = [],
    common_dir: u8[>..] = [],
    work_dir: u8[>..] = [],
    has_work_dir: bool = false,
    bare: bool = false,
    multi_pack: bool = true,
    id_size: i64 = 20,
    // Objects of an untrusted repository are limited in size.
    object_limit: i64 = 0,

    // The prefix of all references, such as refs/namespaces/x/.
    ref_prefix: u8[>..] = [],
    packed_refs: u8[>..] = [],
    packed_start: i64 = 0,
    packed_loaded: bool = false,
    packed_valid: bool = false,
    packed_sorted: bool = false,
    // References below this prefix replace objects.
    replace_base: u8[>..] = [],

    // Directories and pack names. Spans point into text.
    text: u8[>..] = [],
    kept_text: i64 = 0,
    object_dirs: Span[>..] = [],
    indexes: PackIndex[>..] = [],
    packs: StoreFile[>..] = [],
    fans: u32[>..] = [],
    open_files: i64 = 0,
    clock: i64 = 0,
    lost: bool = false,

    stream: Inflater = Inflater {},
    page: u8[>..] = [],
    links: Link[>..] = [],
    deltas: u8[>..] = [],
    work: u8[>..] = [],
    slots: Cached[CACHED_TREES] = [Cached {};CACHED_TREES],
    trees: u8[>..] = [],
}

fn in_text(repo: Repo&, span: Span) -> const u8[:] { repo.text[span.start..span.end] }

fn add_text(repo: Repo&, a: const u8[:], b: const u8[:]) -> Span {
    let start = repo.text.len;
    repo.text.append(a);
    repo.text.append(b);
    Span { start: start, end: repo.text.len }
}

// The longest object that may be read into memory.
fn size_limit(repo: Repo&) -> i64 {
    if repo.object_limit > 0 { min(repo.object_limit, unix::document_limit()) } else { unix::document_limit() }
}

let OPEN_FILES = 128;

fn close_file(repo: Repo&, file: StoreFile&) {
    if file.fd < 0 { return; }
    let _ = unix::hx_close(file.fd);
    file.fd = -1;
    repo.open_files--;
}

// Repositories can have more packs than a process has descriptors. Only a
// multi-pack-index can be another file when it is opened again.
fn close_oldest(repo: Repo&) {
    var oldest = repo.clock+1;
    for &index in repo.indexes {
        if index.file.fd >= 0 && index.format != IndexFormat.Multi { oldest = min(oldest, index.file.used); }
    }
    for &pack in repo.packs { if pack.fd >= 0 { oldest = min(oldest, pack.used); } }
    for &index in repo.indexes { if index.file.used == oldest { close_file(repo, index.file); } }
    for &pack in repo.packs { if pack.used == oldest { close_file(repo, pack); } }
}

fn use_file(repo: Repo&, file: StoreFile&) -> bool {
    repo.clock++;
    file.used = repo.clock;
    if file.fd >= 0 { return true; }
    if repo.open_files == OPEN_FILES { close_oldest(repo); }
    file.fd = unix::hx_open(in_text(repo, file.path), unix::O_NONBLOCK, 0);
    if file.fd < 0 { repo.lost = true; return false; }
    repo.open_files++;
    true
}

// Read exactly data.len bytes.
fn read_at(fd: i64, data: u8[:], at: i64) -> bool {
    var done = 0;
    while done < data.len {
        let n = unix::hx_pread(data[done..], fd, at+done);
        if n <= 0 { return false; }
        done += n;
    }
    true
}

// Forget the packs, before a repack is read or another repository.
fn close_packs(repo: Repo&) {
    for &index in repo.indexes { close_file(repo, index.file); }
    for &pack in repo.packs { close_file(repo, pack); }
    repo.indexes.clear();
    repo.packs.clear();
    repo.fans.clear();
    repo.text.pop_n(repo.text.len-repo.kept_text);
    for &slot in repo.slots { slot = Cached {}; }
    repo.trees.clear();
}
