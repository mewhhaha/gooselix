import std;
import os;
import core.indent;
import core.selection;
import core.auto_pairs;
import core.transaction;
import core.indent.query;
import core.line_ending;
import core.position;
import core.syntax.tree_sitter;
import core.syntax.transport;

fn check_indent(text: const u8[:], marker: const u8[:], style: i64,
                expected: const u8[:], newline: bool = false) {
    var p = find(text, marker);
    assert(p >= 0);
    if newline { p += marker.len; }
    var out: u8[>..] = [];
    assert(hx::treesitter_indent_for_pos(text, p, newline, options(style), out));
    if out != expected { print(marker, " expected ", expected.len, " got ", out.len); }
    assert(out == expected);
}

// A document with a parser.
fn options(style: i64, tab: i64 = 4, heuristic: hx::IndentHeuristic = hx::IndentHeuristic.Hybrid,
           revision: i64 = -1) -> hx::IndentOptions {
    hx::IndentOptions { style: style, tab_width: tab, heuristic: heuristic, comments: true, revision: revision }
}

fn split_at(text: const u8[:], pos: i64, o: hx::IndentOptions, out: u8[>..]&) {
    var tree = hx::IndentTree { revision: o.revision, .. };
    hx::indent_newline_in(tree, text, pos, text[hx::line_start(text, pos)..hx::line_end(text, pos)], o, out);
}

fn check_split(text: const u8[:], marker: const u8[:], revision: i64,
               tree_sitter: const u8[:], hybrid: const u8[:]) {
    let start = find(text, marker);
    assert(start >= 0);
    let pos = start + marker.len;
    var out: u8[>..] = [];
    split_at(text, pos, options(4, 4, hx::IndentHeuristic.TreeSitter, revision), out);
    assert(out == tree_sitter);
    out.clear();
    split_at(text, pos, options(4, 4, hx::IndentHeuristic.Hybrid, revision), out);
    assert(out == hybrid);
}

// Evaluate every requested byte position using both syntax heuristics.
// tests/core_newlines.py compares the exact leading whitespace with Helix.
fn compare_newlines() {
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    var revision = 0;
    for line in split(input, '\0') {
        if line.len == 0 { continue; }
        let lang, rest, _ = split_once(line, '\t');
        let w, tail, _ = split_once(rest, '\t');
        let points, text, _ = split_once(tail, '\t');
        let width, ok = parse_int(w);
        assert(ok);
        ts::activate(lang);
        revision += 1;
        var tree = hx::IndentTree { revision: revision, .. };
        for at in split(points, ',') {
            let pos, good = parse_int(at);
            assert(good);
            for h in [hx::IndentHeuristic.TreeSitter, hx::IndentHeuristic.Hybrid] {
                let line = text[hx::line_start(text, pos)..hx::line_end(text, pos)];
                hx::indent_newline_in(tree, text, pos, line, options(width, 4, h, revision), out);
                out.push(0);
            }
        }
    }
    write_stdout(out);
}

// Compare non-blank lines with the pinned Rust source corpus used by
// helix-core/tests/indent.rs. The query result for existing lines is shared.
fn compare_file(path: const u8[:]) {
    var text: u8[>..] = [];
    assert(read_file(path, text));
    var tree = hx::IndentTree {};
    assert(hx::load_indent_tree(tree, text, 0, true));
    assert(hx::query_indents(tree, text, 0, text.len, -1));
    var line = 0;
    var row = 1;
    var count = 0;
    var out: u8[>..] = [];
    while line < text.len {
        let end = hx::line_end(text, line);
        let first = hx::skip_space(text, line, end);
        if first < end {
            let value = hx::containment_accounting(tree, text, first, false, 4, 4);
            out.clear();
            hx::render_indentation(text, value, 4, 4, out);
            if out != text[line..first] {
                print(path, "\t", row, "\t", first-line, "\t", out.len, "\t", text[first..min(end, first+100)]);
            }
            count += 1;
        }
        line = hx::next_line(text, line);
        row += 1;
    }
    print("checked\t", count);
}

// Every split is checked both with a shared command window and a
// fresh one. Walk the other direction as well, varying widths so an
// earlier cached level cannot survive a change of indentation style.
fn check_shared_splits(text: const u8[:], revision: i64) {
    var tree = hx::IndentTree { revision: revision, .. };
    var shared: u8[>..] = [];
    var fresh: u8[>..] = [];
    hx::index_lines(text, revision);
    for pass in 2 {
        for i in text.len+1 {
            let at = if pass == 0 { i } else { text.len-i };
            if at < text.len && (text[at]&192) == 128 { continue; }
            if at > 0 && at < text.len && text[at-1] == '\r' && text[at] == '\n' { continue; }
            let tab = if pass == 0 { 4 } else { 8 };
            let style = if pass == 0 || i%11 == 0 { 4 } else { 2 };
            for h in [hx::IndentHeuristic.TreeSitter, hx::IndentHeuristic.Hybrid] {
                shared.clear();
                fresh.clear();
                let o = options(style, tab, h, revision);
                let line = text[hx::line_start(text, at)..hx::line_end(text, at)];
                hx::indent_newline_in(tree, text, at, line, o, shared);
                split_at(text, at, o, fresh);
                if shared != fresh { print("split ", at, " expected ", fresh.len, " got ", shared.len); }
                assert(shared == fresh);
            }
        }
    }
    hx::invalidate_lines();
}

fn main() {
    ts::activate("rust");
    let av = args();
    if av.len > 1 {
        if av[1] == "--newlines" { compare_newlines(); }
        else { for file in av[1..] { compare_file(file); } }
        ts::shutdown();
        return;
    }
    if ts::nodes("fn main() {}").len == 0 {
        print("Rust grammar unavailable");
        ts::shutdown();
        return;
    }
    let code = "fn main() {\n    if f() {\n        ok();\n    }\n}\n";
    check_indent(code, "ok()", 4, "        ");
    check_indent(code, "if ", 4, "    ");
    check_indent(code, "}\n}", 4, "    ");
    assert(hx::is_outdent_token_at(code, find(code, "}")));
    assert(!hx::is_outdent_token_at(code, find(code, "ok()")));
    let custom = "fn one() {\n  if true {\n      ok();\n  }\n}\n";
    var result: u8[>..] = [];
    let at = find(custom, "true {")+6;
    split_at(custom, at, options(4, 4, hx::IndentHeuristic.Simple), result);
    assert(result == "");
    split_at(custom, at, options(4, 4, hx::IndentHeuristic.TreeSitter), result);
    assert(result == "        ");
    result.clear();
    split_at(custom, at, options(4, 4, hx::IndentHeuristic.Hybrid), result);
    assert(result == "      ");
    let blank = "fn f() {\n    if true {\n\n    }\n}\n";
    let empty = find(blank, "\n\n")+1;
    result.clear();
    hx::indent_for_empty_line(blank, empty, options(4, 4, hx::IndentHeuristic.Simple, 201), result);
    assert(result == "");
    hx::indent_for_empty_line(blank, empty, options(4, 4, hx::IndentHeuristic.Hybrid, 201), result);
    assert(result == "        ");
    check_indent(code, "if f() {", 4, "        ", true);
    check_indent("fn a() {}", "fn a() {", 4, "", true);
    check_indent("fn a() {\n\tstruct X;\n}", "struct", 0, "\t");
    // Rust macro overlap in helix-term/src/application.rs. The later
    // JSON capture overrides the enclosing token-tree injection. Deliberate
    // local misalignment distinguishes query-based and hybrid baselines.
    if ts::available("json") {
        let response = "fn main() {\n  Ok(json!(lsp::ApplyWorkspaceEditResponse {\n     applied: res.is_ok(),\n     failed_change: res\n         .err(),\n    }))\n}\n";
        check_split(response, "Response {", 1001, "    ", "  ");
        check_split(response, "is_ok(),", 1001, "    ", "     ");
        check_split(response, ".err(),", 1001, "    ", "         ");
        check_split(response, "}))", 1001, "    ", "        ");
    }
    // The string in commands/dap.rs is owned by rust-format-args,
    // which has no indentation query. Use the root Rust tree, even if its
    // format-args-macro parent has a query and no string parser is present.
    let adapter = "fn main() {\n    let config = doc\n        .language_config()\n        .ok_or_else(|| anyhow!(\"No debug adapter available for language\"))?;\n}\n";
    check_split(adapter, "No debug", 1002, "            ", "            ");
    check_shared_splits("fn f() {\r\n\tlet α = long_name;\r\n\tif α { call(\"abc\"); }\r\n}\r\n", 1010);
    ts::activate("python");
    check_shared_splits("if x:\n    text = \"\"\"\n     raw value\n\t  next line\n    \"\"\"\n    use(text)\n", 1011);
    check_indent("print(alpha,\n      beta)", "beta", 4, "      ");
    check_indent("if x:\n    txt = \"\"\"\n     raw\n    \"\"\"", "raw", 4, "     ");
    let body = "if x:\n    txt = \"\"\"\n     raw\n    \"\"\"";
    assert(hx::is_opaque_interior(body, find(body, "raw")));
    assert(!hx::is_opaque_interior(body, find(body, "txt")));
    ts::activate("html");
    check_shared_splits("<div>\n  <script>\n    function f() {\n      return value;\n    }\n  </script>\n</div>", 1012);
    let comment = "<script>\n  // test\n</script>";
    for injections in [true, false] {
        var tree = hx::IndentTree {};
        let token, _ = hx::continued_comment_in(tree, comment, 9, "", injections);
        assert(token == (if injections { "//" } else { "" }));
    }
    var t = hx::Transaction {};
    hx::insert_newline(comment, [hx::point(18)], "\n", "", hx::DEFAULT_PAIRS, options(2), t);
    assert(t.data == "\n  // ");
    check_indent("  <script>let x = 1;</script>", "let", 2, "  ");
    check_indent("<script>\n\n  function f() {\n    function g() {\n\n      run();\n    }\n  }\n</script>", "run", 2, "      ");
    check_indent("<script>\n  first();\n</script><script>\n\n    second();\n</script>", "second", 2, "    ");
    // At an injection boundary the previous line can belong to another
    // language. Recompute the hybrid baseline in that line's own layer.
    if ts::available("css") {
        let style = "<html>\n  <head>\n    <style>\n      a { color: red; }\n    </style>\n  </head>\n</html>\n";
        result.clear();
        split_at(style, 52, options(2, 4, hx::IndentHeuristic.Hybrid), result);
        assert(result == "      ");
    }
    ts::shutdown();
    print("native Tree-sitter indentation tests passed");
}
