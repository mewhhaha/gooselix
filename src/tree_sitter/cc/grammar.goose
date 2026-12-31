// Builds a language from the sources that `tree-sitter generate` leaves in
// a grammar's src directory.
namespace cc;
import std;
import os;
import tree_sitter.language;
import tree_sitter.cc.source;
import tree_sitter.cc.tables;
import tree_sitter.cc.automata;
import tree_sitter.cc.unit;
import tree_sitter.cc.compile;

// The names of external scanners, in the order of Helix.
let SCANNERS: const u8[:][3] = ["scanner.c","scanner.cc","scanner.cpp"];

fn scanner_file(dir: const u8[:], out: u8[>..]&) -> bool {
    for name in SCANNERS {
        out.clear();
        format(out,dir,"/",name);
        if file_exists(out) { return true; }
    }
    false
}

// False with a message in `error` if a source is missing or unusual.
fn read_grammar(dir: const u8[:], lang: language::Language&, error: u8[>..]&) -> bool {
    var file: u8[>..] = [];
    var entries: u8[>..] = [];
    var source = generated::Source {};
    var automata = generated::Automata {};
    format(file,dir,"/parser.c");
    if !generated::open(source,file) || !generated::read_parser(source,automata,lang,entries) {
        error.append(source.error);
        return false;
    }
    if lang.external_token_count == 0 { return true; }
    if !scanner_file(dir,file) { format(error,"no external scanner in ",dir); return false; }
    var unit = Unit {};
    if compile(unit,file,dir,entries,lang) { return true; }
    error.append(unit.error);
    false
}
