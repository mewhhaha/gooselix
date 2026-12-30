import os;
import loader.grammar;
import loader.language_config;
import loader.toml_tree;

fn more(plan: grammar::Plan&, tree: toml::Tree&, source: const u8[:]) -> bool {
    var err: u8[>..] = [];
    return langconfig::add(tree,source,err) && grammar::configure(plan,tree);
}

fn valid(source: const u8[:]) -> bool {
    var tree = toml::Tree {};
    var plan = grammar::Plan {};
    if toml::document(tree,"grammar=[]") < 0 { return false; }
    return more(plan,tree,source);
}

fn main() {
    var plan = grammar::Plan {};
    var tree = toml::Tree {};
    assert(toml::document(tree,grammar::DEFAULTS) == 0);
    assert(grammar::configure(plan,tree));
    assert(plan.grammars.len == 303);
    assert(!grammar::selected(plan,"wren",""));
    assert(more(plan,tree,"[use-grammars]\nexcept = ['ruby']\n"));
    assert(!grammar::selected(plan,"wren","") && !grammar::selected(plan,"ruby",""));
    assert(grammar::selected(plan,"python",""));
    assert(!grammar::selected(plan,"python","ruby,rust"));
    assert(more(plan,tree,"use-grammars = { only = [\"rust\"] }\n"));
    assert(!grammar::selected(plan,"python",""));
    assert(grammar::selected(plan,"rust",""));
    assert(more(plan,tree,"use-grammars.only = ['ruby']\n"));
    assert(grammar::selected(plan,"rust","") && grammar::selected(plan,"ruby",""));
    assert(!grammar::selected(plan,"wren",""));
    assert(more(plan,tree,"[[grammar]]\nname='rust'\nsource={path='~/src/tree-sitter-rust'}\n"));
    assert(plan.grammars.len == 303 && plan.grammars[302].local == "~/src/tree-sitter-rust");
    assert(!valid("[[grammar]]\nname='../bad'\nsource={path='src'}"));
    assert(!valid("[[grammar]]\nname='bad'\nsource={git='g',rev='abc',subpath='../bad'}"));
    assert(!valid("[[grammar]]\nname='one'\nname='two'\nsource={path='src'}"));
    assert(!valid("[[grammar]]\nname='two'\nsource={path='src',git='g',rev='abc'}"));
    assert(!valid("[[grammar]]\nname='two'\n[grammar.source]\ngit='g'\nrev='abc'\nrev='def'"));
    assert(more(plan,tree,"grammar = [{name='rust'}]"));
    assert(plan.grammars[302].local == "~/src/tree-sitter-rust");
    assert(valid("grammar = [{name='ruby', source={path='d'}}]"));
    assert(valid("grammar = [['sample',['src']]]"));
    assert(!valid("grammar = [{name='x', source='src'}]"));
    assert(!valid("grammar = [{name='x', source={git='xyz',rev=2}}]"));
    assert(!valid("grammar = [{name='x', source={git='u',rev='abc',subpath=false}}]"));
    assert(!valid("grammar = [{name='x', source={path='d'}, extra=true}]"));
    assert(!valid("grammar = [{name='x', source={path='d'}}]\\nnot-toml"));
    var labels = grammar::Plan {};
    var filter = toml::Tree {};
    assert(toml::document(filter,"grammar=[]") == 0);
    assert(more(labels,filter,"use-grammars.only = ['βeta','rust,go',' x ','','---']"));
    assert(grammar::selected(labels,"βeta","") && grammar::selected(labels," x ",""));
    assert(grammar::selected(labels,"rust,go","") && grammar::selected(labels,"",""));
    assert(!grammar::selected(labels,"rust","") && !grammar::selected(labels,"x",""));
    assert(!grammar::identifier("βeta") && !grammar::identifier("---"));
    var name: u8[>..] = [];
    name.resize(252,'x');
    assert(grammar::identifier(name));
    name.push('x');
    assert(!grammar::identifier(name));
    print("Grammar configuration tests passed");
    if arg_count() > 1 {
        var action: u8[>..] = [];
        var names: u8[>..] = [];
        arg(1,action);
        if arg_count() > 2 { arg(2,names); }
        else { names.append("rust,python,javascript,html"); }
        assert(grammar::run(action,names));
    }
}
