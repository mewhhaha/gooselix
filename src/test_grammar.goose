import os;
import loader.grammar;

fn main() {
    var plan = grammar::Plan {};
    assert(grammar::configure(plan,grammar::DEFAULTS));
    assert(plan.grammars.len == 303);
    assert(!grammar::selected(plan,"wren",""));
    assert(grammar::configure(plan,"[use-grammars]\nexcept = ['ruby']\n"));
    assert(!grammar::selected(plan,"wren","") && !grammar::selected(plan,"ruby",""));
    assert(grammar::selected(plan,"python",""));
    assert(!grammar::selected(plan,"python","ruby,rust"));
    assert(grammar::configure(plan,"use-grammars = { only = [\"rust\"] }\n"));
    assert(!grammar::selected(plan,"python",""));
    assert(grammar::selected(plan,"rust",""));
    assert(grammar::configure(plan,"use-grammars.only = ['ruby']\n"));
    assert(grammar::selected(plan,"rust","") && grammar::selected(plan,"ruby",""));
    assert(!grammar::selected(plan,"wren",""));
    assert(grammar::configure(plan,"[[grammar]]\nname='rust'\nsource={path='~/src/tree-sitter-rust'}\n"));
    assert(plan.grammars.len == 303 && plan.grammars[0].local == "~/src/tree-sitter-rust");
    assert(!grammar::configure(plan,"[[grammar]]\nname='../bad'\nsource={path='src'}"));
    assert(!grammar::configure(plan,"[[grammar]]\nname='bad'\nsource={git='g',rev='abc',subpath='../bad'}"));
    assert(!grammar::configure(plan,"[[grammar]]\nname='one'\nname='two'\nsource={path='src'}"));
    assert(!grammar::configure(plan,"[[grammar]]\nname='two'\nsource={path='src',git='g',rev='abc'}"));
    assert(!grammar::configure(plan,"[[grammar]]\nname='two'\n[grammar.source]\ngit='g'\nrev='abc'\nrev='def'"));
    var labels = grammar::Plan {};
    assert(grammar::configure(labels,"use-grammars.only = ['βeta','rust,go',' x ','','---']"));
    assert(grammar::selected(labels,"βeta","") && grammar::selected(labels," x ",""));
    assert(grammar::selected(labels,"rust,go","") && grammar::selected(labels,"",""));
    assert(!grammar::selected(labels,"rust","") && !grammar::selected(labels,"x",""));
    assert(!grammar::identifier("βeta") && !grammar::identifier("---"));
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
