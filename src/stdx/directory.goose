// Read Linux filenames as opaque bytes. The buffer may contain the
// unvisited names of parent directories during a depth-first traversal.
namespace disk;
import os;
import stdx.path;
import stdx.remove;
import platform.linux;

struct NameRange { start: i64, end: i64 }

fn sorted_entries(name: const u8[:], meta: path::Metadata, out: u8[>..]&) -> bool {
    var bytes: u8[>..] = [];
    var names: NameRange[>..] = [];
    let item = [NameRange { .. }];
    let budget = unix::document_limit();
    let capacity = budget/bytes_of(item).len;
    let room = budget-out.len;
    let ok = every_entry(name,meta) { child =>
        if names.len >= capacity || bytes.len+names.len+child.len+1 > room { return false; }
        let start = bytes.len;
        bytes.append(child);
        names.push(NameRange { start: start, end: bytes.len });
        true
    };
    if !ok { return false; }
    sort(names) { a,b => compare(bytes[a.start..a.end],bytes[b.start..b.end]) < 0 };
    for part in names {
        out.append(bytes[part.start..part.end]);
        out.push(0);
    }
    true
}
