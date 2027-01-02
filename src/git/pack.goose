// Packs, their indexes and multi-pack indexes, as gix-pack reads them.
// All offsets and counts come from files and are checked before use.
namespace git;

import std;
import binary;
import platform.linux;
import stdx.path;
import git.hash;
import git.inflate;
import git.store;

let FAN_SIZE = 1024;

fn add_fan(repo: Repo&, data: const u8[:]) -> i64, bool {
    let start = repo.fans.len;
    var last: u32 = 0;
    for i in 256 {
        let n = binary::u32be(data, i*4);
        if n < last { repo.fans.pop_n(repo.fans.len-start); return 0, false; }
        repo.fans.push(n);
        last = n;
    }
    return start, true;
}

// Read the header of an .idx file. Its size determines the number of
// 64-bit offsets in version 2.
fn open_index(repo: Repo&, index: PackIndex&) -> bool {
    if index.file.broken || !use_file(repo, index.file) { return false; }
    if index.file.ready { return true; }
    index.file.broken = true;
    let size = path::descriptor(index.file.fd).size;
    var head: u8[8+FAN_SIZE] = [0;8+FAN_SIZE];
    if size < FAN_SIZE+repo.id_size*2 || !read_at(index.file.fd, head[..FAN_SIZE], 0) { return false; }
    let second = head[..4] == "\xfftOc";
    let table = if second { 8 } else { 0 };
    if second && (binary::u32be(head, 4) != 2 || !read_at(index.file.fd, head[..], 0)) { return false; }
    let fan, sorted = add_fan(repo, head[table..table+FAN_SIZE]);
    if !sorted { return false; }
    index.fan = fan;
    index.count = repo.fans[fan+255];
    index.names = table+FAN_SIZE;
    if second {
        index.format = IndexFormat.V2;
        index.offsets = index.names+index.count*(repo.id_size+4);
        index.large = index.offsets+index.count*4;
        let rest = size-index.large-repo.id_size*2;
        if rest < 0 || rest%8 != 0 { return false; }
        index.large_count = rest/8;
    } else if size != index.names+index.count*(repo.id_size+4)+repo.id_size*2 { return false; }
    index.file.broken = false;
    index.file.ready = true;
    true
}

// Position of an object in the sorted names of an index, or -1. Read
// single names until the rest fits into one page.
let INDEX_PAGE = 16384;

fn find_name(repo: Repo&, index: PackIndex&, id: Id) -> i64 {
    let name = id.bytes[..repo.id_size];
    let first = name[0] as i64;
    var low = if first == 0 { 0 } else { repo.fans[index.fan+first-1] as i64 };
    var high = repo.fans[index.fan+first] as i64;
    let skip = if index.format == IndexFormat.V1 { 4 } else { 0 };
    let stride = repo.id_size+skip;
    var loaded = -1;
    while low < high {
        if loaded < 0 && (high-low)*stride <= INDEX_PAGE {
            loaded = low;
            repo.page.resize((high-low)*stride, 0);
            if !read_at(index.file.fd, repo.page[..], index.names+low*stride) { return -1; }
        }
        let middle = (low+high)/2;
        if loaded < 0 {
            repo.page.resize(stride, 0);
            if !read_at(index.file.fd, repo.page[..], index.names+middle*stride) { return -1; }
        }
        let at = (if loaded < 0 { 0 } else { middle-loaded })*stride+skip;
        let order = compare(name, repo.page[at..at+repo.id_size]);
        if order == 0 { return middle; }
        if order < 0 { high = middle; } else { low = middle+1; }
    }
    -1
}

// Look up the pack and the offset at a position. Return pack -1 for an
// entry outside the tables.
fn entry_offset(repo: Repo&, index: PackIndex&, position: i64) -> i64, i64 {
    var data: u8[8] = [0;8];
    var pack = 0;
    var offset = 0;
    if index.format == IndexFormat.V1 {
        if !read_at(index.file.fd, data[..4], index.names+position*(repo.id_size+4)) { return -1, 0; }
        return index.pack, binary::u32be(data, 0);
    }
    if index.format == IndexFormat.V2 {
        if !read_at(index.file.fd, data[..4], index.offsets+position*4) { return -1, 0; }
        offset = binary::u32be(data, 0);
    } else {
        if !read_at(index.file.fd, data[..], index.offsets+position*8) { return -1, 0; }
        pack = binary::u32be(data, 0);
        offset = binary::u32be(data, 4);
        if pack >= index.pack_count { return -1, 0; }
    }
    // A multi-pack index without large offsets uses all 32 bits.
    if offset & 0x80000000 != 0 && (index.large_count > 0 || index.format == IndexFormat.V2) {
        let i = offset & 0x7fffffff;
        if i >= index.large_count || !read_at(index.file.fd, data[..], index.large+i*8) { return -1, 0; }
        let large = binary::u64be(data, 0);
        if large >> 62 != 0 { return -1, 0; }
        offset = large as i64;
    }
    return index.pack+pack, offset;
}

// Chunk sizes follow from the offset of the next chunk.
struct Chunk { start: i64 = 0, size: i64 = -1 }

fn index_chunk(table: const u8[:], id: const u8[:]) -> Chunk {
    for i in table.len/12-1 {
        if table[i*12..i*12+4] != id { continue; }
        let start = binary::u64be(table, i*12+4) as! i64;
        return Chunk { start: start, size: (binary::u64be(table, i*12+16) as! i64)-start };
    }
    Chunk {}
}

// Validate a multi-pack index before any .idx file is ignored because
// of it. names receives its index names, terminated by NUL.
fn open_multi(repo: Repo&, index: PackIndex&, names: u8[>..]&) -> bool {
    if !use_file(repo, index.file) { return false; }
    let fd = index.file.fd;
    let size = path::descriptor(fd).size;
    var head: u8[12] = [0;12];
    if size < 12+5*12+FAN_SIZE+repo.id_size || !read_at(fd, head[..], 0) || head[..4] != "MIDX" ||
       head[4] != 1 || head[5] != (if repo.id_size == 32 { 2 } else { 1 }) { return false; }
    var table: u8[>..] = [];
    table.resize((head[6] as i64+1)*12, 0);
    if !read_at(fd, table[..], 12) { return false; }
    var last = 12+table.len;
    for i in table.len/12 {
        let start = binary::u64be(table, i*12+4) as! i64;
        if start < last || start > size || (i+1 == table.len/12) != (binary::u32be(table, i*12) == 0) { return false; }
        last = start;
    }
    if size-last != repo.id_size { return false; }

    index.format = IndexFormat.Multi;
    index.pack_count = binary::u32be(head, 8);
    let list = index_chunk(table, "PNAM");
    if list.size < index.pack_count || list.size > 16 << 20 { return false; }
    names.resize(list.size, 0);
    if !read_at(fd, names[..], list.start) { return false; }
    var end = 0;
    var previous = 0;
    for i in index.pack_count {
        let n = find(names[end..], "\x00");
        if n < 0 || (i > 0 && compare(names[previous..end-1], names[end..end+n]) >= 0) { return false; }
        previous = end;
        end += n+1;
    }
    for c in names[end..] { if c != 0 { return false; } }
    names.pop_n(names.len-end);

    let fan = index_chunk(table, "OIDF");
    var counts: u8[FAN_SIZE] = [0;FAN_SIZE];
    if fan.size != FAN_SIZE || !read_at(fd, counts[..], fan.start) { return false; }
    let ids = index_chunk(table, "OIDL");
    let offsets = index_chunk(table, "OOFF");
    let large = index_chunk(table, "LOFF");
    index.names = ids.start;
    index.offsets = offsets.start;
    index.large = large.start;
    index.large_count = max(large.size, 0)/8;
    let count = binary::u32be(counts, FAN_SIZE-4) as i64;
    index.count = count;
    if ids.size != count*repo.id_size || offsets.size != count*8 || max(large.size, 0)%8 != 0 { return false; }
    let start, sorted = add_fan(repo, counts[..]);
    index.fan = start;
    index.file.ready = sorted;
    sorted
}

fn open_pack(repo: Repo&, pack: StoreFile&) -> bool {
    if pack.broken || !use_file(repo, pack) { return false; }
    if pack.ready { return true; }
    pack.broken = true;
    var head: u8[12] = [0;12];
    pack.size = path::descriptor(pack.fd).size-repo.id_size;
    if pack.size < 12 || !read_at(pack.fd, head[..], 0) || head[..4] != "PACK" { return false; }
    let version = binary::u32be(head, 4);
    if version != 2 && version != 3 { return false; }
    pack.broken = false;
    pack.ready = true;
    true
}

enum Entry { Bad, Object, Offset, Name }

// Where a pack entry leads: an object or a delta with its base.
struct EntryHead {
    entry: Entry = Entry.Bad,
    kind: Kind = Kind.Broken,
    size: i64 = 0,
    base: i64 = 0,
    name: Id = Id {},
}

// Parse the header at the start of the window. Leave the stream at the
// compressed data.
fn entry_head(repo: Repo&, offset: i64) -> EntryHead {
    let z .= repo.stream;
    var head = EntryHead {};
    // At most 10 bytes of size, then a distance or a name.
    let _ = fill_window(z, 4096);
    let data = z.window[..z.filled];
    if data.len == 0 { return head; }
    var c = data[0] as i64;
    var at = 1;
    let kind = (c >> 4) & 7;
    head.size = c & 15;
    var shift = 4;
    while c & 128 != 0 {
        if at == data.len || shift > 53 { return head; }
        c = data[at];
        at++;
        head.size |= (c & 127) << shift;
        shift += 7;
    }
    // gix also rejects sizes with redundant trailing bytes.
    if at > 1 && c == 0 { return head; }
    if kind >= 1 && kind <= 4 {
        head.kind = [Kind.Commit, Kind.Tree, Kind.Blob, Kind.Tag][kind-1];
        head.entry = Entry.Object;
    } else if kind == 6 {
        var distance = 0;
        loop {
            if at == data.len || distance >> 54 != 0 { return head; }
            c = data[at];
            at++;
            distance = (distance << 7) | (c & 127);
            if c & 128 == 0 { break; }
            distance++;
        }
        head.base = offset-distance;
        // The base lies between the header of the pack and this entry.
        if distance <= 0 || head.base < 12 { return head; }
        head.entry = Entry.Offset;
    } else if kind == 7 {
        if data.len-at < repo.id_size { return head; }
        head.name = id_at(data, at, repo.id_size);
        head.entry = Entry.Name;
        at += repo.id_size;
    }
    z.at = at;
    head
}

// Deflate cannot expand data by more than 1032 to 1.
fn possible_size(size: i64, compressed: i64) -> bool { size/1032 <= compressed }

fn delta_size(delta: const u8[:], at: i64&) -> i64 {
    var size = 0;
    var shift = 0;
    while at < delta.len && shift < 56 {
        let c = delta[at] as i64;
        at++;
        size |= (c & 127) << shift;
        shift += 7;
        if c & 128 == 0 { return size; }
    }
    -1
}

// Rebuild an object from its base. Copies may overlap other copies in
// the base, but have to stay inside it.
fn apply_delta(base: const u8[:], delta: const u8[:], out: u8[>..]&, limit: i64) -> bool {
    out.clear();
    var at = 0;
    let from = delta_size(delta, at);
    let size = delta_size(delta, at);
    if from != base.len || size < 0 || size > limit { return false; }
    while at < delta.len {
        let op = delta[at] as i64;
        at++;
        if op & 128 == 0 {
            if op == 0 || at+op > delta.len || out.len+op > size { return false; }
            out.append(delta[at..at+op]);
            at += op;
            continue;
        }
        var start = 0;
        var count = 0;
        for i in 7 {
            if op & (1 << i) == 0 { continue; }
            if at == delta.len { return false; }
            if i < 4 { start |= (delta[at] as i64) << (i*8); } else { count |= (delta[at] as i64) << (i*8-32); }
            at++;
        }
        if count == 0 { count = 65536; }
        if start+count > base.len || out.len+count > size { return false; }
        out.append(base[start..start+count]);
    }
    out.len == size
}
