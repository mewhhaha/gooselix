// helix-stdx/src/path.rs::compile_path_regex on Linux. Completion
// requires a final path with a slash. gf can also match a bare filename.
namespace path;
import std;
import core.search.matcher;

fn compile_path_regex(re: hxre::Program&, single: bool, suffix: bool) -> bool {
    let unit = "[\\w@.\\-+#$%?!,;~&]|[\\\\]\\s";
    var first: u8[>..] = [];
    format(first, "(?:\\$\\{(?:", unit, "|[/:=])+\\}|(?:", unit, "))");
    var start: u8[>..] = [];
    format(start, "(?:", first, "+|~|[\\w+\\-.]+://??)");
    var pattern: u8[>..] = [];
    format(pattern, "(?-m)(?:", start, "?(?:(?:/(?:", first, "|=)+)+/?|/)");
    if single { format(pattern, "|", start); }
    pattern.push(')');
    if suffix { pattern.push('$'); }
    var err: u8[>..] = [];
    return hxre::compile(re, pattern, false, false, err);
}

var path_pattern = hxre::Program {};
var compiled_pattern = false;

// Return a match touching the cursor, including either quote when a
// filename is quoted. The first matching path wins at shared boundaries.
fn path_at_cursor(text: const u8[:], pos: i64) -> const u8[:] {
    if !compiled_pattern {
        compiled_pattern = compile_path_regex(path_pattern, true, false);
        if !compiled_pattern { return ""; }
    }
    var machine = hxre::Machine {};
    var iter = hxre::Iter {};
    loop {
        let hit = hxre::next_match(path_pattern, machine, text, iter, text.len, false);
        if hit.start < 0 || hit.start > pos+1 { break; }
        if pos <= hit.end { return text[hit.start..hit.end]; }
    }
    return "";
}
