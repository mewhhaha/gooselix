// References as gix-ref 0.65 reads them: loose files, packed-refs,
// symbolic references, linked worktrees and namespaces.
namespace git;

import std;
import platform.linux;
import stdx.path;
import stdx.wtime.digest;
import git.files;
import git.hash;
import git.store;

enum Ref { Missing, Broken, Direct, Symbolic }

// Any other name without a slash could be a file such as "config".
fn pseudo_ref(name: const u8[:]) -> bool {
    for c in name { if !(c >= 'A' && c <= 'Z') && c != '_' { return false; } }
    true
}

// gix_validate::reference::name
fn valid_ref_name(name: const u8[:]) -> bool {
    if name.len == 0 || name[name.len-1] == '.' { return false; }
    for part in split(name, '/') {
        if part.len == 0 || part[0] == '.' || ends_with(part, ".lock") { return false; }
    }
    for c, i in name {
        if c < 32 || c == 127 || find("\\^:[?* ~", [c]) >= 0 { return false; }
        if i > 0 && ((c == '.' && name[i-1] == '.') || (c == '{' && name[i-1] == '@')) { return false; }
    }
    find(name, "/") >= 0 || pseudo_ref(name)
}

// Parse the content of a loose reference. target receives the name that
// a symbolic one points to.
fn parse_ref(text: const u8[:], size: i64, id: Id&, target: u8[>..]&) -> Ref {
    if starts_with(text, "ref: ") {
        var start = 5;
        while start < text.len && text[start] == ' ' { start++; }
        var end = start;
        while end < text.len && text[end] != 0 && text[end] != '\r' && text[end] != '\n' { end++; }
        if !valid_ref_name(text[start..end]) { return Ref.Broken; }
        target.append(text[start..end]);
        return Ref.Symbolic;
    }
    let digits = size*2;
    if text.len < digits || (text.len > digits && ascii::hex_value(text[digits]) >= 0) { return Ref.Broken; }
    let value, ok = parse_id(text[..digits], size);
    id = value;
    if ok { Ref.Direct } else { Ref.Broken }
}

// A linked worktree has its own HEAD and a few private references. Those
// of other worktrees are visible below main-worktree/ and worktrees/.
fn ref_path(repo: Repo&, name: const u8[:], out: u8[>..]&) {
    var private = pseudo_ref(name);
    for prefix in ["refs/bisect/", "refs/rewritten/", "refs/worktree/"] { if starts_with(name, prefix) { private = true; } }
    var local = name;
    if starts_with(name, "main-worktree/") { local = name[14..]; }
    else if starts_with(name, "worktrees/") {
        let slash = find(name[10..], "/");
        let rest = name[10+slash+1..];
        if slash >= 0 && starts_with(rest, "refs/") && !starts_with(rest, "refs/bisect/") &&
           !starts_with(rest, "refs/rewritten/") && !starts_with(rest, "refs/worktree/") { local = rest; }
    }
    out.append(if private { repo.git_dir[..] } else { repo.common_dir[..] });
    out.push('/');
    out.append(repo.ref_prefix);
    out.append(local);
}

// Load packed-refs once. gix trusts the order of a file that claims to
// be sorted, and any other file must be valid as a whole.
fn load_packed_refs(repo: Repo&) -> bool {
    if repo.packed_loaded { return repo.packed_valid; }
    repo.packed_loaded = true;
    repo.packed_valid = false;
    var name: u8[>..] = [];
    path::join(repo.common_dir, "packed-refs", name);
    let status = read_all(name, repo.packed_refs);
    if status < 0 { repo.packed_refs.clear(); repo.packed_valid = status == unix::ENOENT; return repo.packed_valid; }
    let text = repo.packed_refs[..];
    var at = 0;
    if starts_with(text, "#") {
        let head = next_line(text, at);
        if !starts_with(head, "# pack-refs with: ") || text[at-1] != '\n' { return false; }
        for word in split(head[18..], ' ') { if word == "sorted" { repo.packed_sorted = true; } }
    }
    repo.packed_start = at;
    var after_entry = false;
    while !repo.packed_sorted && at < text.len {
        let line = next_line(text, at);
        let peeled = starts_with(line, "^");
        let digits = repo.id_size*2;
        let first = if peeled { 1 } else { 0 };
        if text[at-1] != '\n' || line.len < first+digits || (peeled && !after_entry) { return false; }
        after_entry = !peeled;
        let id, ok = parse_id(line[first..first+digits], repo.id_size);
        let rest = line[first+digits..];
        if !ok || (if peeled { rest.len > 0 } else { !starts_with(rest, " ") || !valid_ref_name(rest[1..]) }) { return false; }
    }
    repo.packed_valid = true;
    true
}

// The line that contains position at, or the entry that a peeled object
// belongs to.
fn packed_line(repo: Repo&, position: i64) -> i64 {
    var at = position;
    loop {
        while at > repo.packed_start && repo.packed_refs[at-1] != '\n' { at--; }
        if at == repo.packed_start || repo.packed_refs[at] != '^' { return at; }
        at--;
    }
}

fn packed_ref(repo: Repo&, name: const u8[:], id: Id&) -> Ref {
    if !load_packed_refs(repo) { return Ref.Broken; }
    let digits = repo.id_size*2;
    let text = repo.packed_refs[..];
    var low = repo.packed_start;
    var high = text.len;
    var broken = false;
    while low < high {
        // Without an order, visit every line.
        let start = if repo.packed_sorted { packed_line(repo, (low+high)/2) } else { low };
        var next = start;
        let line = next_line(text, next);
        while next < high && text[next] == '^' { let _ = next_line(text, next); }
        let valid = line.len > digits+1 && line[digits] == ' ' && text[next-1] == '\n';
        if !valid && repo.packed_sorted { broken = true; }
        let order = if valid { compare(line[digits+1..], name) } else { -1 };
        if order == 0 {
            let value, ok = parse_id(line[..digits], repo.id_size);
            id = value;
            return if ok && valid_ref_name(name) { Ref.Direct } else { Ref.Broken };
        }
        if order > 0 && repo.packed_sorted { high = start; } else { low = next; }
    }
    if broken { Ref.Broken } else { Ref.Missing }
}

// Read one reference by its full name.
fn read_ref(repo: Repo&, name: const u8[:], id: Id&, target: u8[>..]&) -> Ref {
    target.clear();
    var file: u8[>..] = [];
    ref_path(repo, name, file);
    var text: u8[>..] = [];
    let status = read_all(file, text);
    if status == 0 {
        let found = parse_ref(text, repo.id_size, id, target);
        if found == Ref.Symbolic && repo.ref_prefix.len > 0 && starts_with(target, repo.ref_prefix) {
            let rest = target.len-repo.ref_prefix.len;
            target[..rest].move_from(target[repo.ref_prefix.len..]);
            target.pop_n(repo.ref_prefix.len);
        }
        return found;
    }
    if !missing_file(status) { return Ref.Broken; }
    // unix::ENOTDIR also ends the lookup of a packed name in gix.
    if status == unix::ENOTDIR || pseudo_ref(name) || starts_with(name, "refs/worktree/") { return Ref.Missing; }
    file.clear();
    file.append(repo.ref_prefix);
    file.append(name);
    packed_ref(repo, file, id)
}

// Follow a symbolic reference like gix, which also tries the name below
// the usual prefixes. name becomes the full name that was found.
fn find_ref(repo: Repo&, name: u8[>..]&, id: Id&, target: u8[>..]&) -> Ref {
    if pseudo_ref(name) {
        let found = read_ref(repo, name, id, target);
        if found != Ref.Missing { return found; }
    }
    let whole = starts_with(name, "refs/") || starts_with(name, "main-worktree/") || starts_with(name, "worktrees/");
    var full: u8[>..] = [];
    for prefix in ["", "tags/", "heads/", "remotes/"] {
        full.clear();
        if !whole { full.append("refs/"); }
        full.append(prefix);
        full.append(name);
        let found = read_ref(repo, full, id, target);
        if found != Ref.Missing { name.clear(); name.append(full); return found; }
    }
    Ref.Missing
}

enum Head { Broken, Unborn, Branch, Detached }

// Read HEAD. name becomes the full name of its branch and id the object
// at the end of a chain of symbolic references.
fn head(repo: Repo&, name: u8[>..]&, id: Id&) -> Head {
    name.clear();
    let first = read_ref(repo, "HEAD", id, name);
    if first == Ref.Direct { return Head.Detached; }
    if first != Ref.Symbolic { return Head.Broken; }
    var target: u8[>..] = [];
    var found = find_ref(repo, name, id, target);
    if found == Ref.Missing { return Head.Unborn; }
    var next: u8[>..] = [];
    // The limit also ends a cycle.
    for _ in 5 {
        if found != Ref.Symbolic { break; }
        next.clear();
        next.append(target);
        found = find_ref(repo, next, id, target);
    }
    if found == Ref.Direct { Head.Branch } else { Head.Broken }
}

// gix-ref's FullNameRef::shorten
fn short_name(name: const u8[:]) -> const u8[:] {
    for prefix in ["refs/tags/", "refs/heads/", "refs/remotes/"] {
        if starts_with(name, prefix) { return name[prefix.len..]; }
    }
    for prefix in ["refs/notes/", "refs/bisect/", "refs/worktree/", "refs/rewritten/"] {
        if starts_with(name, prefix) { return name[5..]; }
    }
    if starts_with(name, "main-worktree/") && (starts_with(name[14..], "refs/") || pseudo_ref(name[14..])) { return name[14..]; }
    if starts_with(name, "worktrees/") {
        let slash = find(name[10..], "/");
        let rest = name[10+slash+1..];
        if slash >= 0 && (starts_with(rest, "refs/") || pseudo_ref(rest)) { return rest; }
    }
    name
}

// The object that takes the place of another one, if refs/replace/ has one.
fn replaced(repo: Repo&, id: Id) -> Id {
    if repo.replace_base.len == 0 { return id; }
    var name: u8[>..] = [];
    name.append(repo.replace_base);
    write_id(name, id, repo.id_size);
    var other = id;
    var target: u8[>..] = [];
    if read_ref(repo, name, other, target) == Ref.Direct { other } else { id }
}
