// A parser worker on its standard input, for tests/tree_sitter_worker.py.
// The argument is the directory of a generated parser.c.
import std;
import os;
import tree_sitter.cc.grammar;
import tree_sitter.worker;

fn main() {
    let words = args();
    var error: u8[>..] = [];
    if !cc::read_grammar(words[1], tsworker::lang, error) { print("bad grammar ", error); exit(1); }
    tsworker::serve(0);
}
