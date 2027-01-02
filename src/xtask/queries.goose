// xtask/src/main.rs::querycheck
namespace xtask;
import os;
import core.syntax.config;
import core.syntax.query;
import core.syntax.query_result;
import core.syntax.transport;
import xtask.path;
import xtask.helpers;

fn query_check() -> bool {
    if !is_dir(QUERIES) { print("Could not read ", QUERIES); return false; }
    var count = 0;
    var skipped = 0;
    for &language in syntax::LANGUAGES {
        let name = language.name;
        if !selected(name) { continue; }
        if !ts::available(name) { skipped += 1; continue; }
        for kind in [ts::Kind.Highlights, ts::Kind.Locals, ts::Kind.Injections, ts::Kind.Indents,
                     ts::Kind.Textobjects, ts::Kind.Tags, ts::Kind.Rainbows] {
            var query: u8[>..] = [];
            if !ts::read_query(name, kind, query) {
                if query.len > 0 && trim(query).len > 0 { print("Invalid query inheritance in ", name, "/", ts::kind_name(kind)); return false; }
                continue;
            }
            var captures: ts::Capture[>..] = [];
            if !ts::query(name, "\n", kind, 0, 1, captures) {
                print("Failed to compile ", name, "/", ts::kind_name(kind), ".scm ", ts::last_error);
                return false;
            }
            count += 1;
        }
    }
    print(count, " queries compiled. Skipped ", skipped, " languages without installed grammars.");
    print("Query check succeeded");
    true
}
