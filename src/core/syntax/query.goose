// Port of helix-core/src/syntax.rs read_query. Runtime files can override
// the embedded queries without rebuilding the editor. Expand each inherits
// directive where it occurs, preserving the original pattern precedence.
namespace ts;
import os;
import core.syntax.query_sources;
import loader.grammar;

fn slot(kind: const u8[:]) -> i64 {
    for name,i in ["nodes","highlights","textobjects","indents","injections","tags",
                   "locals","rainbows","folds","fold","context"] {
        if kind == name { return i; }
    }
    -1
}

fn embedded_query(sources: const captures::Source[:], key: const u8[:]) -> const u8[:] {
    var lo = 0;
    var hi = sources.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        let cmp = compare(sources[mid].language,key);
        if cmp < 0 { lo = mid + 1; }
        else if cmp > 0 { hi = mid; }
        else { return sources[mid].text; }
    }
    ""
}

// xtask validates checkout files directly, including newly added queries
// that have yet to be collected in query_sources.goose.
var checkout_queries: u8[>..] = [];

fn load_query(language: const u8[:], kind: const u8[:], out: u8[>..]&) {
    if !query_directory(language) || slot(kind) <= 0 { return; }
    var path: u8[>..] = [];
    if checkout_queries.len > 0 {
        format(path,checkout_queries,"/",language,"/",kind,".scm");
        if file_exists(path) { let _ = read_file(path,out); }
        return;
    }
    if grammar::runtime(path) {
        format(path,"/queries/",language,"/",kind,".scm");
        if file_exists(path) && read_file(path,out) { return; }
    }
    if kind == "highlights" {
        out.append(embedded_query(captures::SOURCES,language));
    } else {
        var key: u8[>..] = [];
        format(key,language,"/",kind);
        out.append(embedded_query(captures::QUERIES,key));
    }
}

// A language can name a single query directory even when it is not
// a valid shared library name. Never interpret it as a relative path.
fn query_directory(name: const u8[:]) -> bool {
    name.len > 0 && name.len <= 255 && name != "." && name != ".." &&
    !contains(name,'/') && !contains(name,0)
}

struct QueryStep { language: u8[..255] = "", pos: i64 = -1, end: i64 = -1 }

fn read_query(language: const u8[:], kind: const u8[:], out: u8[>..]&) -> bool {
    if slot(kind) <= 0 || !query_directory(language) { return false; }
    var tasks: QueryStep[>..] = [];
    var source: u8[>..] = [];
    var initial = QueryStep {};
    initial.language.append(language);
    tasks.push(initial);
    while tasks.len > 0 {
        if tasks.len > 128 || source.len > 4194304 { return false; }
        var task = tasks.pop();
        if task.pos < 0 {
            var cycle = false;
            for step in tasks {
                if step.pos >= 0 && step.language == task.language { cycle = true; break; }
            }
            if cycle { continue; }
            task.pos = source.len;
            load_query(task.language,kind,source);
            task.end = source.len;
        }
        while task.pos < task.end {
            let start = task.pos;
            while task.pos < task.end && source[task.pos] != '\n' { task.pos += 1; }
            let line = source[start..task.pos];
            task.pos += 1;
            var directive = trim(line);
            if starts_with(directive,";") {
                while starts_with(directive,";") { directive = trim(directive[1..]); }
                if starts_with(directive,"inherits") {
                    directive = trim(directive[8..]);
                    if starts_with(directive,":") { directive = trim(directive[1..]); }
                    tasks.push(task);
                    var last = directive.len;
                    for off in directive.len + 1 {
                        let j = directive.len - off;
                        if j > 0 && directive[j-1] != ',' { continue; }
                        let name = trim(directive[j..last]);
                        if query_directory(name) {
                            var parent = QueryStep {};
                            parent.language.append(name);
                            tasks.push(parent);
                        }
                        last = j - 1;
                    }
                    break;
                }
            }
            out.append(line);
            out.push('\n');
        }
    }
    return trim(out).len > 0;
}
