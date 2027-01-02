// The submodules that .gitmodules declares, as gix-submodule 0.32 reads
// them. See LICENSE-gitoxide.
namespace git;

import std;
import stdx.path;
import git.config;
import git.files;
import git.hash;
import git.index;
import git.odb;
import git.store;
import git.tree;

// Which changes of a submodule do not count.
enum Ignore { Unset, Nothing, Untracked, Dirty, All, Invalid }

struct Module { name: Span, path: Span, ignore: Ignore }

// Sorted by path. The first declaration of a path counts.
root struct Modules { text: u8[>..] = [], list: Module[>..] = [] }

fn module_name(m: const Modules&, module: Module) -> const u8[:] { m.text[module.name.start..module.name.end] }
fn module_path(m: const Modules&, module: Module) -> const u8[:] { m.text[module.path.start..module.path.end] }

fn parse_ignore(value: const u8[:]) -> Ignore {
    if value == "none" { return Ignore.Nothing; }
    if value == "untracked" { return Ignore.Untracked; }
    if value == "dirty" { return Ignore.Dirty; }
    if value == "all" { Ignore.All } else { Ignore.Invalid }
}

// The name of the blob with .gitmodules in the index or else in HEAD.
fn stored_modules(repo: Repo&, index: const Index&, tree: Id) -> Id, bool {
    for e in index.entries { if entry_path(index, e) == ".gitmodules" { return e.id, true; } }
    if null_id(tree) { return tree, true; }
    var entry = TreeEntry {};
    let found = tree_entry(repo, tree, ".gitmodules", entry);
    if found == Lookup.Found { return entry.id, true; }
    return Id {}, found == Lookup.Missing;
}

// Read the file from the worktree, or its last version if it is not there.
// Never follow a symlink. The text stays empty without a declaration.
fn read_modules(repo: Repo&, index: const Index&, tree: Id, out: u8[>..]&) -> bool {
    var name: u8[>..] = [];
    path::join(repo.work_dir, ".gitmodules", name);
    let meta, status = path::metadata_result(name, false);
    if meta.exists && meta.mode & MODE_TYPE != MODE_LINK { return read_all(name, out, false) == 0; }
    if !meta.exists && !missing_file(status) { return false; }
    let id, ok = stored_modules(repo, index, tree);
    if !ok || null_id(id) { return ok; }
    is_object(read_object(repo, id, out))
}

fn add_text_span(m: Modules&, text: const u8[:]) -> Span {
    let start = m.text.len;
    m.text.append(text);
    Span { start: start, end: m.text.len }
}

// A path has to stay inside the worktree. gix leaves out all others.
fn valid_module_path(file: const u8[:]) -> bool {
    var plain: u8[>..] = [];
    file.len > 0 && file[0] != '/' && normalize_path(file, "", plain)
}

// Join the sections with the same name. Later values replace earlier ones.
fn join_sections(m: Modules&) {
    let bytes = m.text[..];
    sort(m.list) { a, b =>
        let order = compare(bytes[a.name.start..a.name.end], bytes[b.name.start..b.name.end]);
        order < 0 || (order == 0 && a.name.start < b.name.start)
    };
    var kept = 0;
    for part in m.list {
        if kept == 0 || module_name(m, m.list[kept-1]) != module_name(m, part) {
            m.list[kept] = part;
            kept++;
            continue;
        }
        let whole .= m.list[kept-1];
        if part.path.end >= 0 { whole.path = part.path; }
        if part.ignore != Ignore.Unset { whole.ignore = part.ignore; }
    }
    m.list.pop_n(m.list.len-kept);
}

fn add_sections(m: Modules&, file: const Config&) {
    for s in file.sections {
        if !has_subsection(s) || !same_name(section_name(file, s), "submodule") { continue; }
        let location, ok = section_value(file, s, "path");
        let ignore, set = section_value(file, s, "ignore");
        m.list.push(Module {
            name: add_text_span(m, subsection_name(file, s)),
            path: if ok { add_text_span(m, location) } else { Span { start: 0, end: -1 } },
            ignore: if set { parse_ignore(ignore) } else { Ignore.Unset },
        });
    }
}

// The configuration of the repository can replace the ignore setting.
fn override_modules(m: Modules&, c: const Config&) {
    for s in c.sections {
        if !has_subsection(s) || !same_name(section_name(c, s), "submodule") { continue; }
        let ignore, set = section_value(c, s, "ignore");
        let i = if set { module_at(m, subsection_name(c, s), false) } else { -1 };
        if i >= 0 { m.list[i].ignore = parse_ignore(ignore); }
    }
}

fn load_modules(m: Modules&, repo: Repo&, c: const Config&, index: const Index&, tree: Id) -> bool {
    var text: u8[>..] = [];
    var file = Config {};
    m.text.clear();
    m.list.clear();
    if !read_modules(repo, index, tree, text) || !parse_config(file, text, "", ConfigSource.Local, true) { return false; }
    add_sections(m, file);
    join_sections(m);
    override_modules(m, c);
    var kept = 0;
    for module in m.list {
        if module.path.end < 0 || !valid_module_path(module_path(m, module)) { continue; }
        m.list[kept] = module;
        kept++;
    }
    m.list.pop_n(m.list.len-kept);
    let bytes = m.text[..];
    sort(m.list) { a, b =>
        let order = compare(bytes[a.path.start..a.path.end], bytes[b.path.start..b.path.end]);
        order < 0 || (order == 0 && a.name.start < b.name.start)
    };
    true
}

// Return the position of the declaration with a path, or a name before
// the list is sorted by path. Return -1 without one.
fn module_at(m: const Modules&, text: const u8[:], by_path: bool = true) -> i64 {
    var low = 0;
    var high = m.list.len;
    while low < high {
        let middle = (low+high)/2;
        let module = m.list[middle];
        let key = if by_path { module_path(m, module) } else { module_name(m, module) };
        if compare(key, text) < 0 { low = middle+1; } else { high = middle; }
    }
    if low == m.list.len { return -1; }
    let key = if by_path { module_path(m, m.list[low]) } else { module_name(m, m.list[low]) };
    if key == text { low } else { -1 }
}

// gix refuses names that could lead out of the directory for modules.
fn valid_module_name(name: const u8[:]) -> bool {
    var start = 0;
    for i in name.len+1 {
        if i < name.len && name[i] != '/' && name[i] != '\\' { continue; }
        if name[start..i] == ".." { return false; }
        start = i+1;
    }
    name.len > 0
}
