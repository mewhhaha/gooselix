// Changes on one side of the index, before and after rename tracking.
namespace git;

import std;
import platform.linux;
import git.hash;
import git.store;

enum Found { Consumed, Added, Deleted, Modified, Conflict, Untracked, Renamed }

struct Change {
    path: Span,
    kind: Found,
    // Zero unless the content can take part in a rename.
    mode: i64 = 0,
    id: Id = Id {},
    // The position of the source of a rename.
    from: i64 = -1,
}

root struct Changes { text: u8[>..] = [], list: Change[>..] = [] }

// More changes than anyone can look at. A few small trees that contain each
// other can stand for any number of files.
let CHANGE_LIMIT = 1 << 21;
let CHANGE_TEXT = 1 << 28;

fn clear_changes(c: Changes&) { c.text.clear(); c.list.clear(); }

fn change_path(c: const Changes&, i: i64) -> const u8[:] { c.text[c.list[i].path.start..c.list[i].path.end] }

fn add_change(c: Changes&, file: const u8[:], kind: Found, mode: i64 = 0, id: Id = Id {}) -> bool {
    let limit = unix::document_limit();
    if c.list.len >= min(CHANGE_LIMIT, limit/bytes_of([Change { path: Span {}, kind: kind, .. }]).len) ||
       file.len > min(CHANGE_TEXT, limit)-c.text.len { return false; }
    let start = c.text.len;
    c.text.append(file);
    c.list.push(Change { path: Span { start: start, end: c.text.len }, kind: kind, mode: mode, id: id, .. });
    true
}

fn append_changes(c: Changes&, more: const Changes&) -> bool {
    for change, i in more.list {
        if !add_change(c, change_path(more, i), change.kind, change.mode, change.id) { return false; }
    }
    true
}
