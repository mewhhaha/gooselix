// Port of helix-core/src/syntax.rs read_query. Runtime files can override
// the embedded queries without rebuilding the editor. Expand each inherits
// directive where it occurs, preserving the original pattern precedence.
namespace ts;
import os;
import core.chars;
import core.search.compiler;
import core.search.matcher;
import stdx.fs;
import core.syntax.query_sources;
import loader.runtime;

// What can be asked about a tree: its nodes, or one of the queries of its
// language. The place in this list is the slot of a query in a worker.
enum Kind {
    Nodes, Highlights, Textobjects, Indents, Injections, Tags, Locals, Rainbows, Folds, Fold, Context,
}
const KINDS = [Kind.Nodes, Kind.Highlights, Kind.Textobjects, Kind.Indents, Kind.Injections, Kind.Tags,
               Kind.Locals, Kind.Rainbows, Kind.Folds, Kind.Fold, Kind.Context];

fn slot(kind: Kind) -> i64 {
    for known, i in KINDS { if known == kind { return i; } }
    0
}

// The name of its query file.
fn kind_name(kind: Kind) -> const u8[:] {
    match kind {
        Nodes => "nodes",
        Highlights => "highlights",
        Textobjects => "textobjects",
        Indents => "indents",
        Injections => "injections",
        Tags => "tags",
        Locals => "locals",
        Rainbows => "rainbows",
        Folds => "folds",
        Fold => "fold",
        Context => "context",
    }
}

fn embedded_query(sources: const captures::Source[:], key: const u8[:], out: u8[>..]&) -> bool {
    var lo = 0;
    var hi = sources.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        let cmp = compare(sources[mid].language, key);
        if cmp < 0 { lo = mid + 1; }
        else if cmp > 0 { hi = mid; }
        else { out.append(sources[mid].text); return true; }
    }
    false
}

// xtask validates checkout files directly, including newly added queries
// that have yet to be collected in query_sources.goose.
var checkout_queries: u8[>..] = [];

const QUERY_LIMIT = 4194304;

// read_to_string treats a file containing invalid UTF-8 as unreadable.
// Append only this file's bytes so a broken parent leaves its child intact.
fn read_source(path: const u8[:], out: u8[>..]&) -> bool {
    let at = out.len;
    if !disk::prefix(path, QUERY_LIMIT+1-at, out) || !hx::valid_utf8(out[at..]) {
        out.pop_n(out.len-at);
        return false;
    }
    true
}

// A readable, empty override is present for --health and suppresses
// the query in all lower priority runtimes.
fn load_query(language: const u8[:], kind: Kind, out: u8[>..]&) -> bool {
    if !query_directory(language) || kind == Kind.Nodes { return false; }
    var path: u8[>..] = [];
    if checkout_queries.len > 0 {
        format(path, checkout_queries, "/", language, "/", kind_name(kind), ".scm");
        return read_source(path, out);
    }
    var relative: u8[>..] = [];
    format(relative, "queries/", language, "/", kind_name(kind), ".scm");
    if runtime::locate(relative, path) { return read_source(path, out); }
    if kind == Kind.Highlights { return embedded_query(captures::SOURCES, language, out); }
    var key: u8[>..] = [];
    format(key, language, "/", kind_name(kind));
    embedded_query(captures::QUERIES, key, out)
}

// A language can name a single query directory even when it is not
// a valid grammar file name. Never interpret it as a relative path.
fn query_directory(name: const u8[:]) -> bool {
    name.len > 0 && name.len <= 255 && name != "." && name != ".." &&
    !contains(name, '/') && !contains(name, 0)
}

// tree_house::read_query expands each match in place, including the
// whitespace matched by the directive. Commas do not consume spaces.
// Each frame holds one query and a cursor into its pending parent list,
// so a long list costs no additional stack space.
var inherits = hxre::Program {};

struct QueryStep {
    language: u8[..255] = "",
    pos: i64 = -1,
    end: i64 = -1,
    parent: i64 = -1,
    last: i64 = -1,
}

fn pending_query(name: const u8[:]) -> QueryStep {
    var step = QueryStep {};
    step.language.append(name);
    step
}

fn read_query(language: const u8[:], kind: Kind, out: u8[>..]&) -> bool {
    if kind == Kind.Nodes || !query_directory(language) { return false; }
    var tasks: QueryStep[>..] = [pending_query(language)];
    var source: u8[>..] = [];
    var machine = hxre::Machine {};
    let start = out.len;
    while tasks.len > 0 {
        if tasks.len > 128 || out.len-start > QUERY_LIMIT { return false; }
        var task = tasks.pop();
        if task.pos < 0 {
            task.pos = source.len;
            let _ = load_query(task.language, kind, source);
            task.end = source.len;
            if source.len > QUERY_LIMIT { return false; }
        } else {
            // Complete the "\n{}\n" around the previous parent.
            out.push('\n');
        }
        if task.parent < 0 {
            if find(source[task.pos..task.end], "inherits") < 0 {
                out.append(source[task.pos..task.end]);
                continue;
            }
            if inherits.ops.len == 0 {
                var err: u8[>..] = [];
                if !hxre::compile(inherits, ";+\\s*inherits\\s*:?\\s*([a-z_,()-]+)\\s*", false, false, err) {
                    return false;
                }
            }
            let hit = hxre::find_match(inherits, machine, source, task.pos, task.end, true);
            if hit.start < 0 {
                out.append(source[task.pos..task.end]);
                continue;
            }
            out.append(source[task.pos..hit.start]);
            task.pos = hit.end;
            hxre::capture_slots(machine, hit.trail, inherits.groups.len);
            task.parent = machine.slots[2];
            task.last = machine.slots[3];
        }
        let first = task.parent;
        var end = first;
        while end < task.last && source[end] != ',' { end += 1; }
        task.parent = if end < task.last { end+1 } else { -1 };
        tasks.push(task);
        out.push('\n');
        let name = source[first..end];
        if !query_directory(name) { continue; }
        var cycle = false;
        for &step in tasks {
            if step.language == name { cycle = true; break; }
        }
        if !cycle { tasks.push(pending_query(name)); }
    }
    // Directives that lead to no source still leave a valid, empty query.
    out.len-start <= QUERY_LIMIT && out.len > start
}
