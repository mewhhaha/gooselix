// xtask/src/main.rs. Run from the repository root.
import os;
import core.syntax.query;
import core.syntax.transport;
import xtask.path;
import xtask.docgen;
import xtask.queries;
import xtask.themes;
import xtask.indent;
import xtask.highlight;

fn run() -> bool {
    if arg_count() < 2 {
        print("Usage: make xtask ARGS='<task> [filters]'\n\n",
              "  docgen [--check]         Generate or check command and language tables\n",
              "  theme-check [themes]     Validate theme definitions and inheritance\n",
              "  query-check [languages]  Compile queries for installed grammars\n",
              "  indent-check [languages] Check reindent and newline behavior\n",
              "  highlight-check [languages] Check caret assertions for winning captures\n",
              "  highlight-check --dump <language> <file>  Print captures and source text");
        return true;
    }
    var task: u8[>..] = [];
    arg(1, task);
    var option: u8[>..] = [];
    if arg_count() > 2 { arg(2, option); }
    if task == "docgen" && (option.len == 0 || option == "--check") {
        return xtask::docgen(option == "--check");
    }
    if task == "theme-check" { return xtask::theme_check(); }
    ts::checkout_queries.append(xtask::QUERIES);
    if task == "query-check" { return xtask::query_check(); }
    if task == "indent-check" { return xtask::indent_check(); }
    if task == "highlight-check" { return xtask::highlight_check(option == "--dump"); }
    print("Invalid task name: ", task);
    false
}

fn main() {
    let ok = run();
    ts::shutdown();
    if !ok { exit(1); }
}
