import std;
import os;
import core.syntax.cursor;
import core.syntax.tree_sitter;
import core.syntax.transport;
import core.object;
import core.auto_pairs;
import core.comment.dispatch;
import core.transaction;
import core.syntax;
import core.syntax.textobject_cache;
import core.selection;
import core.structure;
import core.syntax.node_range;

// An incomplete expression can insert empty identifiers in front of a
// closing delimiter, or leave them inside the preceding expression.
fn empty_nodes() {
    var nodes: hx::SyntaxNode[>..] = [];
    let root = hx::add_node(nodes,-1,hx::NodeKind.Document,0,4);
    let first = hx::add_node(nodes,root,hx::NodeKind.Scope,0,2);
    let _ = hx::add_node(nodes,first,hx::NodeKind.Identifier,2,2);
    let body = hx::add_node(nodes,root,hx::NodeKind.Scope,2,4);
    let open = hx::add_node(nodes,body,hx::NodeKind.Token,2,3);
    let missing = hx::add_node(nodes,body,hx::NodeKind.Expression,3,3);
    let id = hx::add_node(nodes,missing,hx::NodeKind.Identifier,3,3);
    let close = hx::add_node(nodes,body,hx::NodeKind.Token,3,4);
    for &node in nodes { node.native = true; node.empty_at_point = node.start == node.end; }
    assert(hx::descendant(nodes,2,2) == open);
    assert(hx::descendant(nodes,3,3) == id);
    assert(hx::descendant(nodes,3,4) == close);
    assert(hx::descendant(nodes,3,4,true) == body);
    assert(hx::covering_node(nodes,3,3,false) == close);
    assert(hx::covering_node(nodes,3,3,true) == id);
    assert(hx::descendant(nodes,4,4) == root);
    nodes[missing].empty_at_point = false;
    assert(hx::descendant(nodes,3,3) == close);
    // A hidden zero-width sibling can stop a point lookup at the
    // enclosing expression. Cursor movement still reaches the token.
    nodes[close].after_empty = true;
    assert(hx::descendant(nodes,3,3) == body);
    assert(hx::descendant(nodes,3,4) == close);
    assert(hx::covering_node(nodes,3,3,false) == close);
}

// Each incomplete <a> adds two outstanding match states to the HTML
// textobject query. At Tree-house's 256-state limit the outer capture
// disappears, so selecting its contents preserves the original range.
fn textobject_limit() {
    for count in [127,128] {
        var html: u8[>..] = [];
        html.append("<div>\n");
        for _ in count { html.append("<a>"); }
        html.append("\n</div>\n");
        let here = hx::range(21,22);
        let picked = hx::textobject_syntax(html,here,'x',false,4000+count);
        if count == 127 { assert(picked == hx::range(6,388)); }
        else { assert(picked == here); }
    }
}

fn main() {
    empty_nodes();
    if arg_count() > 1 { syntax_cases(); return; }
    ts::activate("rust");
    let rust = "/// Increments\nfn inc(x: usize) -> usize { x + 1 }\n/// Decrements\nfn dec(x: usize) -> usize { x - 1 }\n";
    if ts::nodes(rust).len == 0 {
        print("Rust grammar unavailable");
        ts::shutdown();
        return;
    }
    assert(ts::objects(rust).len > 0);
    let doc = syntax::language_id("rust");
    let literal = "fn f() { let x = json!({\n   \"a\": 1,\n}); }\n";
    assert(hx::pair_language(literal,hx::range(24,25),doc,-1,39) == syntax::language_id("json"));
    assert(hx::pair_language(literal,hx::range(1,2),doc,-1,39) == doc);
    assert(hx::pair_language(literal,hx::range(24,25),doc,-1,'x') == doc);
    assert(hx::pair_language(literal,hx::range(24,25),doc,-1,'x',"xy") == syntax::language_id("json"));
    assert(hx::goto_object(rust,hx::range(0,1),'f',1) == hx::range(15,50));
    assert(hx::goto_object(rust,hx::range(0,1),'f',2) == hx::range(66,101));
    assert(hx::goto_object(rust,hx::range(15,101),'f',-1) == hx::range(15,50));
    assert(hx::textobject_syntax(rust,hx::range(43,44),'f',true) == hx::range(15,50));
    assert(hx::textobject_syntax(rust,hx::range(43,44),'f',false) == hx::range(41,50));
    var symbols: hx::Symbol[>..] = [];
    hx::syntax_symbols(rust,symbols);
    assert(symbols.len == 2 && rust[symbols[1].name_start..symbols[1].name_end] == "dec");
    let code = "fn foo() {\n    let result = if true {\n        \"yes\"\n    } else {\n        \"no\"\n    }\n}\n";
    assert(hx::move_parent_node_end(code,hx::range(77,78),true,false) == hx::range(83,84));
    assert(hx::move_parent_node_end(code,hx::range(63,64),false,false) == hx::range(58,59));
    let list = "let a = [\n    1,\n    2,\n    3,\n    4,\n    5,\n];\n";
    var ranges: hx::Range[>..] = [hx::range(8,46)];
    var primary = 0;
    hx::select_all_children(list,ranges,primary);
    assert(ranges.len == 5 && ranges[1] == hx::range(21,22));
    ranges.pop_n(4);
    ranges.push(hx::range(28,36));
    hx::select_all_siblings(list,ranges,primary);
    assert(ranges.len == 2 && primary == 1 && ranges[0] == hx::range(4,5) && ranges[1] == hx::range(8,46));
    let s = "fn foo() -> &'static str { \"(hello world)\" }\n";
    assert(hx::find_matching_bracket_fuzzy(s,34) == 41);
    assert(hx::find_matching_bracket(s,41) == 27);
    let macro = "\\\nfn foo() {\n    if let Some(_) = None {\n        testing!(\"foo)\");\n    }\n}\n";
    let r = hx::range(61,60);
    assert(hx::fragment(macro,hx::textobject_pair_syntax(macro,r,-1,false,1)) == "foo)");
    assert(hx::fragment(macro,hx::textobject_pair_syntax(macro,r,-1,true,2)) == "(\"foo)\")");
    assert(hx::fragment(macro,hx::textobject_pair_syntax(macro,r,-1,true,3)) == "{\n        testing!(\"foo)\");\n    }");
    large_document();
    ts::activate("html");
    textobject_limit();
    let html = "<script>let x = 1;</script>\n";
    assert(hx::expand_selection(html,hx::range(13,12)) == hx::range(17,12));
    assert(hx::expand_selection(html,hx::range(18,8)) == hx::range(27,0));
    assert(hx::shrink_selection(html,hx::range(17,12)) == hx::range(13,12));
    assert(hx::select_sibling(html,hx::range(13,12),true) == hx::range(14,15));
    assert(hx::select_sibling(html,hx::range(13,12),false) == hx::range(11,8));
    let js = "<script>function add(a,b) { return a+b; } function sub() {}</script>";
    let here = hx::range(17,18);
    let add = hx::textobject_syntax(js,here,'f',true,201);
    assert(hx::fragment(js,add) == "function add(a,b) { return a+b; }");
    assert(hx::textobject_syntax(js,here,'f',true,201) == add);
    assert(hx::object_entries.len == 1);
    let island = hx::object_query.layer;
    assert(island > 0 && hx::object_query.extents.len > 0);
    let next = hx::goto_object(js,here,'f',1,201);
    assert(hx::fragment(js,next) == "function sub() {}");
    assert(hx::object_query.layer == island);
    let host = hx::range(1,2);
    assert(hx::goto_object(js,host,'f',1,201) == host);
    assert(hx::object_entries.len == 3 && hx::object_query.layer == 0);
    // Identical length and language still require a new revision.
    let edited = "<script>function bar(a,b) { return a+b; } function baz() {}</script>";
    assert(js.len == edited.len);
    hx::prepare_object_cache(edited,202);
    assert(hx::object_query.layer < 0 && hx::object_entries.len == 0);
    let inner_body = hx::textobject_syntax(edited,here,'f',true,202);
    assert(hx::fragment(edited,inner_body) == "function bar(a,b) { return a+b; }");
    var t = hx::Transaction {};
    let id = syntax::language_id("html");
    assert(hx::pair_language(html,hx::range(13,12),id,-1,'<') == syntax::language_id("javascript"));
    let inner = syntax::language_id("javascript");
    assert(hx::pair_language(html,hx::range(13,12),id,-1,' ',"default",false) == id);
    assert(hx::pair_language(html,hx::range(13,12),id,-1,' ',"default",true) == inner);
    assert(hx::pair_language(html,hx::range(13,12),id,-1,' ',"  ",false) == inner);
    assert(hx::pair_language("<script>()</script>",hx::range(10,9),id,-1,' ',"default",false) == id);
    assert(hx::pair_language("<script>();</script>",hx::range(10,9),id,-1,32,"default",false) == inner);
    assert(hx::pair_language("<script>(  )</script>",hx::range(11,10),id,-1,-1,"default",false) == inner);
    assert(hx::pair_language(html,hx::range(18,8),id,-1,'<') == id);
    assert(hx::pair_language(html,hx::range(13,12),id,-1,-2) == id);
    var content: u8[>..] = [];
    content.append("<script>\n  var x;\n</script>");
    hx::toggle_comments(content,[hx::range(13,14)],0,"toggle_comments",id,t);
    assert(hx::prepare(t,content.len));
    hx::apply_text(content,t);
    assert(content == "<script>\n  // var x;\n</script>");
    hx::reset(t);
    hx::toggle_comments(content,[hx::range(13,14)],0,"toggle_comments",id,t);
    assert(hx::prepare(t,content.len));
    hx::apply_text(content,t);
    assert(content == "<script>\n  var x;\n</script>");
    content.clear();
    content.append("<script>\n  // one\n  // two\n</script>\n");
    hx::reset(t);
    hx::join_selections(content,[hx::point(12)],id,true,t,801);
    assert(hx::prepare(t,content.len));
    hx::apply_text(content,t);
    assert(content == "<script>\n  // one two\n</script>\n");
    assert(t.selection.len == 1 && t.selection[0].head == 17);
    ts::shutdown();
    print("native Tree-sitter object tests passed");
}

fn large_document() {
    var text: u8[>..] = [];
    let line = "fn call() { other(value); }\n";
    for _ in 5000 { text.append(line); }
    let base = 3321*line.len;
    let pos = base+find(line,"value");
    let r = hx::range(pos,pos+1);
    let revision = 836;
    let selected = hx::expand_selection(text,r,revision);
    assert(hx::fragment(text,selected) == "value");
    assert(hx::cursor_nodes.len < 200);
    let count = hx::cursor_nodes.len;
    assert(hx::find_matching_bracket_fuzzy(text,pos,revision) == pos+5);
    assert(hx::cursor_nodes.len == count);
    assert(hx::move_parent_node_end(text,r,true,false,revision) == hx::range(pos+5,pos+6));
    let parens = hx::textobject_pair_syntax(text,r,'(',true,1,revision);
    assert(hx::fragment(text,parens) == "(value)");
    var ranges: hx::Range[>..] = [hx::range(base,base+line.len-1)];
    var primary = 0;
    hx::select_all_siblings(text,ranges,primary,revision);
    assert(ranges.len == 5000 && ranges[4999].head == text.len-1);
    // Replacing a single byte retains the length but invalidates the branch.
    text[pos] = ' ';
    assert(hx::expand_selection(text,r,revision+1) != selected);
}

fn emit(output: u8[>..]&, r: hx::Range) {
    format(output,r.anchor,",",r.head,"\t");
}

// Output the same sequence of byte ranges as the optional reference
// adapter in tests/core_reference.py for each selection in the batch.
fn syntax_cases() {
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    read_stdin(input);
    var rev = 1;
    for line in split(input,'\0') {
        if line.len == 0 { continue; }
        let lang,rest,_ = split_once(line,'\t');
        let points,text,_ = split_once(rest,'\t');
        ts::activate(lang);
        rev += 1;
        for pair in split(points,';') {
            let start,end,_ = split_once(pair,',');
            let a,_ = parse_int(start);
            let b,_ = parse_int(end);
            let r = hx::range(a,b);
            emit(out,hx::expand_selection(text,r,rev));
            emit(out,hx::shrink_selection(text,r,rev));
            for d in [true,false] { emit(out,hx::select_sibling(text,r,d,rev)); }
            for siblings in [false,true] {
                var ranges: hx::Range[>..] = [r];
                var primary = 0;
                hx::select_children(text,ranges,primary,siblings,rev);
                for rr,i in ranges {
                    if i > 0 { out.push(';'); }
                    format(out,rr.anchor,",",rr.head);
                }
                out.push('\t');
            }
            for d in [true,false] {
                for extend in [false,true] {
                    emit(out,hx::move_parent_node_end(text,r,d,extend,rev));
                }
            }
            for fuzzy in [false,true] {
                format(out,hx::matching_bracket(text,hx::cursor(text,r),fuzzy,rev),"\t");
            }
            for ch in [-1,'(','[','{','<','"','\'','|',96] {
                for n in 1..3 { emit(out,hx::textobject_pair_syntax(text,r,ch,true,n,rev)); }
            }
            for ch in ['f','t','a','c','T','e','x'] {
                for around in [false,true] { emit(out,hx::textobject_syntax(text,r,ch,around,rev)); }
                for d in [1,-1] { emit(out,hx::goto_object(text,r,ch,d,rev)); }
            }
            out.push('\n');
        }
    }
    write_stdout(out);
    ts::shutdown();
}
