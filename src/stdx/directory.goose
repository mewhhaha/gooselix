// Read Linux filenames as opaque bytes. The buffer may contain the
// unvisited names of parent directories during a depth-first traversal.
namespace disk;
import os;
import stdx.bytes;
import stdx.path;
import stdx.remove;
import platform.linux;

struct NameRange { start: i64, end: i64 }

root struct DirectoryNames {
    bytes: u8[>..] = [],
    ranges: NameRange[>..] = [],
}

fn remember_name(names: DirectoryNames&, child: const u8[:], room: i64) -> bool {
    if names.ranges.len >= unix::document_limit()/bytes_of([NameRange { .. }]).len ||
       names.bytes.len + names.ranges.len + child.len + 1 > room { return false; }
    let start = names.bytes.len;
    names.bytes.append(child);
    names.ranges.push(NameRange { start, names.bytes.len });
    true
}

// Sorting offsets keeps names compact even for large search paths. A
// merged list (PATH, theme roots) only needs one copy of each spelling.
fn sorted_names(names: DirectoryNames&, out: u8[>..]&, unique: bool = false) {
    let text = names.bytes[..];
    sort(names.ranges) { a, b => bytes::compare(text[a.start..a.end], text[b.start..b.end]) < 0 };
    var previous = NameRange { .. };
    for part, i in names.ranges {
        let name = text[part.start..part.end];
        if unique && i > 0 && text[previous.start..previous.end] == name { continue; }
        out.append(name);
        out.push(0);
        previous = part;
    }
}

fn sorted_entries(name: const u8[:], meta: path::Metadata, out: u8[>..]&) -> bool {
    var names = DirectoryNames {};
    let room = unix::document_limit()-out.len;
    let ok = every_entry(name, meta) { child => remember_name(names, child, room) };
    if !ok { return false; }
    sorted_names(names, out);
    true
}

fn sorted_entries(name: const u8[:], out: u8[>..]&) -> bool {
    var target: u8[>..] = [];
    path::resolve_target(name, target) && sorted_entries(target, path::metadata(target), out)
}
