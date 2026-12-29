// helix-vcs/src/status.rs. Decode Git's NUL-delimited status directly so file
// names containing tabs, arrows, line breaks and non-ASCII bytes survive.
namespace vcs;

import std;

enum ChangeKind { None, Untracked, Added, Modified, Conflict, Deleted, Renamed }

fn label(kind: ChangeKind) -> const u8[:] {
    match kind {
        None => "",
        Untracked => "untracked",
        Added => "added",
        Modified => "modified",
        Conflict => "conflict",
        Deleted => "deleted",
        Renamed => "renamed",
    }
}

struct FileChange {
    path: const u8[:], from: const u8[:] = "",
    staged: ChangeKind, unstaged: ChangeKind,
}

fn change_kind(c: u8) -> ChangeKind {
    match c {
        '?' => ChangeKind.Untracked,
        'A' => ChangeKind.Added,
        'M', 'T' => ChangeKind.Modified,
        'D' => ChangeKind.Deleted,
        'R', 'C' => ChangeKind.Renamed,
        'U' => ChangeKind.Conflict,
        _ => ChangeKind.None,
    }
}

fn parse_status<F>(data: const u8[:]) -> bool {
    var p = 0;
    while p < data.len {
        if p + 3 > data.len || data[p + 2] != ' ' { return false; }
        let x = data[p];
        let y = data[p + 1];
        p += 3;
        let size = find(data[p..], "\x00");
        if size <= 0 { return false; }
        let path = data[p..p + size];
        p += size + 1;
        if x == '!' { continue; }
        var original: const u8[:] = data[..0];
        if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
            let from_len = find(data[p..], "\x00");
            if from_len <= 0 { return false; }
            original = data[p..p + from_len];
            p += from_len + 1;
        }
        let conflict = x == 'U' || y == 'U' || (x == y && (x == 'D' || x == 'A'));
        let change = FileChange {
            path: path,
            from: original,
            staged: if x == '?' || conflict { ChangeKind.None } else { change_kind(x) },
            unstaged: if conflict { ChangeKind.Conflict } else { change_kind(y) },
        };
        if !F(change) { break; }
    }
    true
}
