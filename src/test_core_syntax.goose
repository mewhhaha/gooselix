import std;
import core.syntax.tree_sitter;
import core.syntax.transport;
import core.object;
import core.selection;
import core.structure;

fn main() {
    ts::activate("rust");
    let rust = "/// Increments\nfn inc(x: usize) -> usize { x + 1 }\n/// Decrements\nfn dec(x: usize) -> usize { x - 1 }\n";
    if ts::nodes(rust).len == 0 {
        print("Rust grammar unavailable");
        ts::shutdown();
        return;
    }
    assert(ts::objects(rust).len > 0);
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
    ts::activate("html");
    let html = "<script>let x = 1;</script>\n";
    assert(hx::expand_selection(html,hx::range(13,12)) == hx::range(17,12));
    assert(hx::expand_selection(html,hx::range(18,8)) == hx::range(27,0));
    assert(hx::shrink_selection(html,hx::range(17,12)) == hx::range(13,12));
    assert(hx::select_sibling(html,hx::range(13,12),true) == hx::range(14,15));
    assert(hx::select_sibling(html,hx::range(13,12),false) == hx::range(11,8));
    ts::shutdown();
    print("native Tree-sitter object tests passed");
}
