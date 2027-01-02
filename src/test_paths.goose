// Compare byte boundaries and path conversions to helix-stdx.
import os;
import core.search.matcher;
import stdx.path_pattern;
import stdx.env;
import stdx.uri;

fn spans(input: const u8[:], pattern: const hxre::Program&, out: u8[>..]&) {
    var machine = hxre::Machine {};
    var iter = hxre::Iter {};
    loop {
        let hit = hxre::next_match(pattern, machine, input, iter, input.len, false);
        if hit.start < 0 { return; }
        format(out, hit.start, ",", hit.end, ";");
    }
}

fn main() {
    var bare = hxre::Program {};
    var with_slash = hxre::Program {};
    assert(path::compile_path_regex(bare, true, false));
    assert(path::compile_path_regex(with_slash, false, false));
    var data: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(data);
    for row in split(data, 0) {
        if row.len == 0 { continue; }
        let text = row[1..];
        let op = row[0];
        if op == 'p' {
            spans(text, with_slash, out);
            out.push('|');
            spans(text, bare, out);
        } else if op == 'e' { path::expand_variables(text, out); }
        else if op == 't' { path::expand(text, out); }
        else if op == 'u' {
            let scheme = uri::scheme(text);
            if scheme.len > 0 {
                format(out, scheme, "|", uri::path_part(text), "|");
                let _ = uri::to_file_path(text, out);
            }
        } else if op == 'f' || op == 'd' {
            let _ = uri::from_file_path(text, out, op == 'd');
        } else if op == 'c' { let _ = path::canonicalize(text, out); }
        else if op == 'r' {
            var cwd: u8[>..] = [];
            var short: u8[>..] = [];
            assert(path::working_dir(cwd));
            out.append(path::display(text, cwd, short));
        } else { assert(false); }
        out.push(0);
    }
    write_stdout(out);
}
