// Rename tracking of gix-diff 0.65: pair deleted and new files first by
// their blob and then by the lines they share. See LICENSE-gitoxide.
namespace git;

import std;
import core.diff;
import platform.linux;
import stdx.path;
import git.attributes;
import git.changes;
import git.config;
import git.driver;
import git.files;
import git.filter;
import git.hash;
import git.mapping;
import git.odb;
import git.store;
import git.tree;
import git.worktree;

// Helix does not compare contents beyond this number of pairs.
let RENAME_PAIRS = 1000;
// Limits the search among many files with the same content.
let MANY_CHANGES = 100000;

// A deleted or new file. text is its content once loaded.
struct Rewrite { change: i64, id: Id, added: bool, link: bool, done: bool = false, loaded: bool = false, text: Span = Span {} }

root struct Tracker {
    items: Rewrite[>..] = [],
    text: u8[>..] = [],
    options: DiffOptions = DiffOptions {},
    // Whether new files come from the worktree.
    worktree: bool = false,
    error: u8[>..] = [],
}

struct DiffOptions { algorithm: diff::Algorithm = diff::Algorithm.Myers, large: i64 = 536870912 }

fn diff_algorithm(name: const u8[:]) -> diff::Algorithm {
    if same_name(name, "myers") || same_name(name, "default") { return diff::Algorithm.Myers; }
    if same_name(name, "minimal") { diff::Algorithm.Minimal } else { diff::Algorithm.Histogram }
}

fn diff_options(c: const Config&) -> DiffOptions {
    var o = DiffOptions {};
    let name, named = config_string(c, "diff.algorithm");
    if named { o.algorithm = diff_algorithm(name); }
    let size, sized = config_string(c, "core.bigFileThreshold");
    let n, ok = parse_integer(size);
    if sized && ok && n >= 0 { o.large = n; }
    o
}

// How the diff attribute of a file affects the comparison.
struct DiffDriver { binary: Setting = Setting.Missing, converts: bool = false, chosen: bool = false, algorithm: diff::Algorithm = diff::Algorithm.Myers }

fn binary_setting(c: const Config&, s: ConfigSection, fallback: Setting) -> Setting {
    let id = last_entry(c, s, "binary");
    if id < 0 { return fallback; }
    let value, ok = section_value(c, s, "binary");
    if !ok { return Setting.On; }
    let on, valid = parse_boolean(value);
    if !valid { return Setting.Missing; }
    if on { Setting.On } else { Setting.Off }
}

fn diff_driver(c: const Config&, s: const AttributeStack&) -> DiffDriver {
    var d = DiffDriver {};
    let state = attribute_state(s, ATTR_DIFF);
    if state == State.Unset { d.binary = Setting.On; }
    if state != State.Value { return d; }
    let name = attribute_value(s, ATTR_DIFF);
    if name.len == 0 { return d; }
    for section in c.sections {
        if !has_subsection(section) || !trusted_section(section) || subsection_name(c, section) != name ||
           !same_name(section_name(c, section), "diff") { continue; }
        d.binary = binary_setting(c, section, d.binary);
        let _, converts = section_value(c, section, "textconv");
        if converts { d.converts = true; }
        let algorithm, chosen = section_value(c, section, "algorithm");
        if chosen { d.chosen = true; d.algorithm = diff_algorithm(algorithm); }
    }
    // The converter itself never runs for a status.
    if d.converts && d.binary == Setting.On { d.binary = Setting.Off; }
    d
}

fn add_rewrites(t: Tracker&, c: const Changes&) -> bool {
    t.items.clear();
    t.text.clear();
    t.error.clear();
    var sources = false;
    var targets = false;
    for change, i in c.list {
        let added = change.kind == Found.Added || change.kind == Found.Untracked;
        if change.mode == 0 || (!added && change.kind != Found.Deleted) { continue; }
        if added { targets = true; } else { sources = true; }
        t.items.push(Rewrite { change: i, id: change.id, added: added, link: change.mode & MODE_TYPE == MODE_LINK, .. });
    }
    if !sources || !targets { t.items.clear(); return false; }
    let text = c.text[..];
    let list = c.list[..];
    sort(t.items) { a, b =>
        let order = compare(a.id.bytes[..], b.id.bytes[..]);
        let p = list[a.change].path;
        let q = list[b.change].path;
        let names = if order != 0 { order } else { compare(text[p.start..p.end], text[q.start..q.end]) };
        names < 0 || (names == 0 && a.change < b.change)
    };
    true
}

fn pair(t: Tracker&, c: Changes&, source: i64, target: i64) {
    t.items[source].done = true;
    t.items[target].done = true;
    let from = t.items[source].change;
    let to = t.items[target].change;
    c.list[from].kind = Found.Consumed;
    c.list[to].kind = Found.Renamed;
    c.list[to].from = from;
}

// Pair the files of the group a..b, which have the same content. The first
// source in path order wins. Return the number of steps gix would take.
fn pair_group(t: Tracker&, c: Changes&, a: i64, b: i64) -> i64 {
    var next = [a, a];
    var steps = 0;
    for target in a..b {
        if !t.items[target].added { continue; }
        let class = if t.items[target].link { 1 } else { 0 };
        var i = next[class];
        while i < b && (t.items[i].added || t.items[i].done || t.items[i].link != t.items[target].link) { i++; }
        next[class] = i;
        steps += min(i, b-1)-a+1;
        if i < b { pair(t, c, i, target); }
    }
    steps
}

fn pair_identical(t: Tracker&, c: Changes&, empty: Id) -> bool {
    var steps = 0;
    var a = 0;
    while a < t.items.len {
        var b = a+1;
        while b < t.items.len && t.items[b].id == t.items[a].id { b++; }
        if t.items[a].id != empty { steps += pair_group(t, c, a, b); }
        if t.items.len >= MANY_CHANGES && steps > RENAME_PAIRS*RENAME_PAIRS { return false; }
        a = b;
    }
    true
}

fn open_failure(t: Tracker&, file: const u8[:]) -> bool {
    format(t.error, "Entry at '", file, "' could not be opened for reading or read from");
    false
}

// Read the content of a new file the way it would enter the repository.
// A missing file counts as an empty one, which is similar to nothing. A
// file that does not fit in memory gets the same treatment.
fn load_file(t: Tracker&, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&, map: const BlobMap&,
             file: const u8[:], id: Id, out: u8[>..]&) -> bool {
    let v, ok = conversion_at(f, s, repo, map, file, t.error);
    if !ok { return false; }
    let parent = enter_directory(w, parent_dir(file));
    let status = if parent < 0 { parent } else { read_all(file_name(file), out, false, parent) };
    if status == unix::EFBIG { out.clear(); }
    if status == unix::ENOENT || status == unix::EFBIG { return true; }
    if status < 0 { return open_failure(t, file); }
    raw(v) || to_git(f, repo, v, file, id, out, t.error)
}

// Load an item and return the driver for its path. Binary files get no text.
fn load_item(t: Tracker&, i: i64, c: const Changes&, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&,
             map: const BlobMap&, config: const Config&) -> DiffDriver, bool {
    let item = t.items[i];
    let file = change_path(c, item.change);
    if !find_attributes(s, repo, map, file) {
        format(t.error, "Failed to obtain attributes for ", if item.added { "new" } else { "old" }, " resource at '", file, "'");
        return DiffDriver {}, false;
    }
    var driver = diff_driver(config, s);
    if item.loaded { return driver, true; }
    var data: u8[>..] = [];
    if item.added && t.worktree {
        if !load_file(t, w, f, s, repo, map, file, item.id, data) { return driver, false; }
    } else if read_object(repo, item.id, data) != Kind.Blob {
        t.error.append("An object with id ");
        write_id(t.error, item.id, repo.id_size);
        t.error.append(" could not be found");
        return driver, false;
    }
    let text = driver.binary == Setting.Off || (driver.converts && !item.added);
    let binary = driver.binary == Setting.On || (!text && (data.len > t.options.large || index(data[..min(data.len, 8000)], 0) >= 0));
    t.items[i].loaded = true;
    if binary || data.len > unix::document_limit()-t.text.len { return driver, true; }
    let start = t.text.len;
    t.text.append(data);
    t.items[i].text = Span { start: start, end: t.text.len };
    return driver, true;
}

// The bytes of the unchanged lines in old. A line includes its terminator.
fn shared_bytes(old: const u8[:], new: const u8[:], algorithm: diff::Algorithm) -> i64 {
    if old == new { return old.len; }
    var a: i64[>..] = [];
    var b: i64[>..] = [];
    let limit = unix::document_limit();
    if !diff::index_lines(old, a, limit) || !diff::index_lines(new, b, limit) { return 0; }
    if old.len == 0 || old[old.len-1] == '\n' { a.pop_n(1); }
    if new.len == 0 || new[new.len-1] == '\n' { b.pop_n(1); }
    var removed: bool[>..] = [];
    var added: bool[>..] = [];
    if !diff::line_masks(old, new, a, b, removed, added, algorithm) { return 0; }
    var count = old.len;
    for gone, i in removed { if gone { count -= a[i+1]-a[i]; } }
    count
}

fn similar(old: const u8[:], new: const u8[:], algorithm: diff::Algorithm) -> bool {
    let size = max(old.len, new.len);
    if size == 0 || size > 2*min(old.len, new.len) { return false; }
    2*shared_bytes(old, new, algorithm) >= size
}

// Compare the files that are left in the order of their blobs. The first
// source that shares half of its content wins.
fn pair_similar(t: Tracker&, c: Changes&, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&,
                map: const BlobMap&, config: const Config&) -> bool {
    for target in t.items.len {
        if !t.items[target].added || t.items[target].done || t.items[target].link || t.items[target].id == w.empty { continue; }
        for source in t.items.len {
            if t.items[source].added || t.items[source].done || t.items[source].link { continue; }
            if !t.items[target].loaded {
                let _, ready = load_item(t, target, c, w, f, s, repo, map, config);
                if !ready { return false; }
            }
            let driver, ok = load_item(t, source, c, w, f, s, repo, map, config);
            if !ok { return false; }
            let old = t.items[source].text;
            let new = t.items[target].text;
            let algorithm = if driver.chosen { driver.algorithm } else { t.options.algorithm };
            if similar(t.text[old.start..old.end], t.text[new.start..new.end], algorithm) {
                pair(t, c, source, target);
                break;
            }
        }
    }
    true
}

// Find renames among the changes. On failure t.error has the reason.
fn track_renames(t: Tracker&, c: Changes&, w: Worktree&, f: Filters&, s: AttributeStack&, repo: Repo&,
                 map: const BlobMap&, config: const Config&) -> bool {
    if !add_rewrites(t, c) || !pair_identical(t, c, w.empty) { return true; }
    var sources = 0;
    var targets = 0;
    for item in t.items {
        if item.done { continue; }
        if item.added { targets++; } else { sources++; }
    }
    sources*targets > RENAME_PAIRS || pair_similar(t, c, w, f, s, repo, map, config)
}
