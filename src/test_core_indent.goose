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
    var p = find(text,marker);
    assert(p >= 0);
    if newline { p += marker.len; }
    var out: u8[>..] = [];
    assert(hx::treesitter_indent_for_pos(text,p,style,4,newline,out));
    if out != expected { print(marker," expected ",expected.len," got ",out.len); }
    assert(out == expected);
}

// Compare non-blank lines with the pinned Rust source corpus used by
// helix-core/tests/indent.rs. The query result for existing lines is shared.
fn compare_file(path: const u8[:]) {
    var text: u8[>..] = [];
    assert(read_file(path,text));
    var tree = hx::IndentTree {};
    assert(hx::load_indent_tree(tree,text,0));
    assert(hx::query_indents(tree,text,0,text.len,-1));
    var line = 0;
    var row = 1;
    var count = 0;
    var out: u8[>..] = [];
    while line < text.len {
        let end = hx::line_end(text,line);
        let first = hx::skip_space(text,line,end);
        if first < end {
            let value = hx::containment_accounting(tree,text,first,false,4,4);
            out.clear();
            hx::render_indentation(text,value,4,4,out);
            if out != text[line..first] {
                print(path,"\t",row,"\t",first-line,"\t",out.len,"\t",text[first..min(end,first+100)]);
            }
            count += 1;
        }
        line = hx::next_line(text,line);
        row += 1;
    }
    print("checked\t",count);
}

fn main() {
    ts::activate("rust");
    let av = args();
    if av.len > 1 {
        for file in av[1..] { compare_file(file); }
        ts::shutdown();
        return;
    }
    if ts::nodes("fn main() {}").len == 0 {
        print("Rust grammar unavailable");
        ts::shutdown();
        return;
    }
    let code = "fn main() {\n    if f() {\n        ok();\n    }\n}\n";
    check_indent(code,"ok()",4,"        ");
    check_indent(code,"if ",4,"    ");
    check_indent(code,"}\n}",4,"    ");
    assert(hx::is_outdent_token_at(code,find(code,"}")));
    assert(!hx::is_outdent_token_at(code,find(code,"ok()")));
    let custom = "fn one() {\n  if true {\n      ok();\n  }\n}\n";
    var result: u8[>..] = [];
    let at = find(custom,"true {")+6;
    hx::indent_for_newline(custom,at,4,4,true,result,"simple");
    assert(result == "");
    hx::indent_for_newline(custom,at,4,4,true,result,"tree-sitter");
    assert(result == "        ");
    result.clear();
    hx::indent_for_newline(custom,at,4,4,true,result,"hybrid");
    assert(result == "      ");
    check_indent(code,"if f() {",4,"        ",true);
    check_indent("fn a() {}","fn a() {",4,"",true);
    check_indent("fn a() {\n\tstruct X;\n}","struct",0,"\t");
    ts::activate("python");
    check_indent("print(alpha,\n      beta)","beta",4,"      ");
    check_indent("if x:\n    txt = \"\"\"\n     raw\n    \"\"\"","raw",4,"     ");
    let body = "if x:\n    txt = \"\"\"\n     raw\n    \"\"\"";
    assert(hx::is_opaque_interior(body,find(body,"raw")));
    assert(!hx::is_opaque_interior(body,find(body,"txt")));
    ts::activate("html");
    let comment = "<script>\n  // test\n</script>";
    assert(hx::continued_line_comment_token(comment,9,"",true) == "//");
    assert(hx::continued_line_comment_token(comment,9,"",false) == "");
    var t = hx::Transaction {};
    hx::insert_newline(comment,[hx::point(18)],"\n",2,4,true,"",hx::DEFAULT_PAIRS,t,"hybrid",true);
    assert(t.data == "\n  // ");
    check_indent("  <script>let x = 1;</script>","let",2,"  ");
    check_indent("<script>\n\n  function f() {\n    function g() {\n\n      run();\n    }\n  }\n</script>","run",2,"      ");
    check_indent("<script>\n  first();\n</script><script>\n\n    second();\n</script>","second",2,"    ");
    ts::shutdown();
    print("native Tree-sitter indentation tests passed");
}
