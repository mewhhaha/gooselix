// Builds a language from the sources that `tree-sitter generate` leaves in
// a grammar's src directory.
namespace cc;
import std;
import os;
import stdx.path;
import tree_sitter.language;
import tree_sitter.cc.source;
import tree_sitter.cc.tables;
import tree_sitter.cc.automata;
import tree_sitter.cc.unit;
import tree_sitter.cc.compile;

// The names of external scanners, in the order of Helix.
let SCANNERS: const u8[:][3] = ["scanner.c", "scanner.cc", "scanner.cpp"];

fn scanner_file(dir: const u8[:], out: u8[>..]&) -> bool {
    for name in SCANNERS {
        out.clear();
        format(out, dir, "/", name);
        if path::regular(out) { return true; }
    }
    false
}

// False with a message in `error` if a source is missing or unusual. The
// scanner may include only files below `root`.
fn read_grammar(dir: const u8[:], lang: language::Language&, error: u8[>..]&, root_dir: const u8[:] = "") -> bool {
    var file: u8[>..] = [];
    var entries: u8[>..] = [];
    var source = generated::Source {};
    var automata = generated::Automata {};
    format(file, dir, "/parser.c");
    if !generated::open(source, file) { format(error, "cannot read ", file); return false; }
    if !generated::read_parser(source, automata, lang, entries) {
        error.append(source.error);
        return false;
    }
    if lang.external_token_count == 0 { return true; }
    if !scanner_file(dir, file) { format(error, "no external scanner in ", dir); return false; }
    var unit = Unit {};
    if root_dir.len > 0 && !path::canonicalize(root_dir, unit.source_root) { format(error, "cannot find ", root_dir); return false; }
    if compile(unit, file, dir, entries, lang) { return true; }
    error.append(unit.error);
    false
}
