// Loose objects: one zlib stream with a header such as "blob 12".
namespace git;

import std;
import platform.linux;
import stdx.path;
import stdx.wtime.digest;
import git.files;
import git.hash;
import git.inflate;
import git.store;
import git.pack;

let LOOSE_HEAD = 64;

fn kind_name(name: const u8[:]) -> Kind {
    if name == "blob" { Kind.Blob } else if name == "tree" { Kind.Tree }
    else if name == "commit" { Kind.Commit } else if name == "tag" { Kind.Tag } else { Kind.Broken }
}

// Return the kind, the size of the object and the length of the header.
fn loose_head(data: const u8[:]) -> Kind, i64, i64 {
    let end = find(data, "\x00");
    let space = find(data, " ");
    if space < 0 || end < space { return Kind.Broken, 0, 0; }
    let size, ok = parse_int(data[space+1..end]);
    if !ok || size < 0 { return Kind.Broken, 0, 0; }
    return kind_name(data[..space]), size, end+1;
}

fn read_loose(repo: Repo&, dir: const u8[:], id: Id, out: u8[>..]&) -> Kind {
    var name: u8[>..] = [];
    name.append(dir);
    name.push('/');
    wrt::digest_hex(id.bytes[..1], name);
    name.push('/');
    wrt::digest_hex(id.bytes[1..repo.id_size], name);
    let fd = unix::hx_open(name, unix::O_NONBLOCK, 0);
    if fd == unix::ENOENT || fd == unix::ENOTDIR { return Kind.Missing; }
    if fd < 0 { return Kind.Broken; }
    defer { let _ = unix::hx_close(fd); }
    let file = path::descriptor(fd).size;
    let z .= repo.stream;
    var start: u8[LOOSE_HEAD] = [0;LOOSE_HEAD];
    open_stream(z, fd, 0, file);
    let found, first = inflate(z, start[..]);
    let kind, size, skip = loose_head(start[..found]);
    if kind == Kind.Broken || first == Inflated.Corrupt || size > size_limit(repo)-LOOSE_HEAD ||
       !possible_size(size, file) { return Kind.Broken; }
    out.clear();
    if first == Inflated.End {
        out.append(start[skip..found]);
        return if out.len == size { kind } else { Kind.Broken };
    }
    out.resize(skip+size, 0);
    open_stream(z, fd, 0, file);
    // Like gix, ignore any data after the announced size.
    let n, status = inflate(z, out[..]);
    if n < out.len || status == Inflated.Corrupt { return Kind.Broken; }
    out[..size].move_from(out[skip..]);
    out.pop_n(skip);
    kind
}
