// Workspace regex searches report complete lines. A multiline expression
// can merge adjacent hits, preserving both the first and last preview row.
namespace hgrep;
import std;
import core.line_ending;
import core.search.compiler;
import core.search.matcher;
import core.search.program;

struct Scan {
    it: hxre::Iter = hxre::Iter {},
    pos: i64 = 0,
    row: i64 = 0,
    last_row: i64 = -1,
}

struct Rows { first: i64 = -1, last: i64 = -1, extend: bool = false }

fn compile(p: hxre::Program&, pattern: const u8[:], smart_case: bool) -> bool {
    var err: u8[>..] = [];
    return hxre::compile(p,pattern,smart_case,false,err);
}

fn multiline(p: const hxre::Program&) -> bool {
    for op in p.ops { if hxre::consumes(p,op,'\n') { return true; } }
    return false;
}

// A pending hit leaves the matcher and line counters intact. The caller
// can cancel by discarding this cursor, or resume with a new deadline.
fn next_rows(p: const hxre::Program&, m: hxre::Machine&, text: const u8[:],
             s: Scan&, multiple: bool, deadline_ns: i64) -> Rows {
    let hit = hxre::resume_match(p,m,text,s.it,deadline_ns);
    if hit.start < 0 { return Rows { first:hit.start, .. }; }
    if hit.start == text.len && (text.len == 0 || text[text.len-1] == '\n') { return Rows {}; }
    s.row += hx::count_newlines(text[s.pos..],hit.start-s.pos);
    s.pos = hit.start;
    let extent = if hit.end > hit.start { hit.end-1-hit.start } else { 0 };
    let last = s.row+hx::count_newlines(text[hit.start..],extent);
    if !multiple {
        s.it.at = max(s.it.at,hit.start+hx::nth_newline(text[hit.start..],1));
        if s.it.at == text.len { s.it.at += 1; }
    }
    let extend = s.last_row >= 0 && s.row <= s.last_row+(if multiple { 1 } else { 0 });
    s.last_row = max(s.last_row,last);
    return Rows { first:s.row,last:s.last_row,extend:extend };
}
