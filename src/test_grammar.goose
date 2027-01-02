import os;
import stdx.bundle;
import json;
import lsp.jsonrpc;
import loader.grammar_build;
import loader.language_config;
import loader.toml_tree;

fn more(plan: grammar::Plan&, tree: toml::Tree&, source: const u8[:]) -> bool {
    var err: u8[>..] = [];
    return langconfig::add(tree, source, err) && grammar::configure(plan, tree);
}

fn valid(source: const u8[:]) -> bool {
    var tree = toml::Tree {};
    var plan = grammar::Plan {};
    if toml::document(tree, "grammar=[]") < 0 { return false; }
    return more(plan, tree, source);
}

// Parse and merge configuration files without running external commands.
fn configuration(input: const u8[:]) {
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let request, err = json::parse(input, nodes, strings);
    assert(err.len == 0);
    var tree = toml::Tree {};
    var plan = grammar::Plan {};
    var msg: u8[>..] = [];
    assert(toml::document(tree, "grammar=[]") == 0);
    var file .= rpc::first(request);
    while file {
        if !langconfig::add(tree, rpc::text(file), msg) { print("null"); return; }
        file .= file.next;
    }
    if !grammar::configure(plan, tree) { print("null"); return; }
    var out: u8[>..] = [];
    out.push('[');
    for &source, i in plan.grammars {
        if i > 0 { out.push(','); }
        out.push('[');
        json::format_string(out, source.name);
        out.push(',');
        json::format_bool(out, grammar::selected(plan, source.name, ""));
        if source.is_local {
            out.push(',');
            json::format_string(out, source.local);
        } else {
            for field in [source.remote[..], source.rev[..], source.subpath[..]] {
                out.push(',');
                json::format_string(out, field);
            }
        }
        out.push(']');
    }
    out.push(']');
    print(out);
}

fn main() {
    let av = args();
    if av.len > 1 && av[1] == "--configs" {
        var input: u8[>..] = [];
        read_stdin(input);
        for line in split(input, '\n') { if line.len > 0 { configuration(line); } }
        return;
    }
    var plan = grammar::Plan {};
    var tree = toml::Tree {};
    var defaults: u8[>..] = [];
    assert(bundle::read("languages.toml", defaults) && toml::document(tree, defaults) == 0);
    assert(grammar::configure(plan, tree));
    assert(plan.grammars.len == 303);
    assert(!grammar::selected(plan, "wren", ""));
    assert(more(plan, tree, "[use-grammars]\nexcept = ['ruby']\n"));
    assert(!grammar::selected(plan, "wren", "") && !grammar::selected(plan, "ruby", ""));
    assert(grammar::selected(plan, "python", ""));
    assert(!grammar::selected(plan, "python", "ruby,rust"));
    assert(more(plan, tree, "use-grammars = { only = [\"rust\"] }\n"));
    assert(!grammar::selected(plan, "python", ""));
    assert(grammar::selected(plan, "rust", ""));
    assert(more(plan, tree, "use-grammars.only = ['ruby']\n"));
    assert(grammar::selected(plan, "rust", "") && grammar::selected(plan, "ruby", ""));
    assert(!grammar::selected(plan, "wren", ""));
    assert(more(plan, tree, "[[grammar]]\nname='rust'\nsource={path='~/src/tree-sitter-rust'}\n"));
    assert(plan.grammars.len == 303 && plan.grammars[302].local == "~/src/tree-sitter-rust");
    assert(!valid("[[grammar]]\nname='../bad'\nsource={path='src'}"));
    assert(!valid("[[grammar]]\nname='bad'\nsource={git='g',rev='abc',subpath='../bad'}"));
    assert(!valid("[[grammar]]\nname='one'\nname='two'\nsource={path='src'}"));
    assert(valid("[[grammar]]\nname='two'\nsource={path='src',git='g',rev='abc'}"));
    assert(!valid("[[grammar]]\nname='two'\n[grammar.source]\ngit='g'\nrev='abc'\nrev='def'"));
    assert(more(plan, tree, "grammar = [{name='rust'}]"));
    assert(plan.grammars[302].local == "~/src/tree-sitter-rust");
    assert(valid("grammar = [{name='ruby', source={path='d'}}]"));
    assert(!valid("grammar = [['sample',['src']]]"));
    assert(valid("grammar = [['sample',{path='src'}]]"));
    assert(!valid("grammar = [{name='x', source='src'}]"));
    assert(!valid("grammar = [{name='x', source={git='xyz',rev=2}}]"));
    assert(!valid("grammar = [{name='x', source={git='u',rev='abc',subpath=false}}]"));
    assert(!valid("grammar = [{name='x', source={path='d'}, extra=true}]"));
    assert(!valid("grammar = [{name='x', source={path='d'}}]\\nnot-toml"));
    var labels = grammar::Plan {};
    var filter = toml::Tree {};
    assert(toml::document(filter, "grammar=[]") == 0);
    assert(more(labels, filter, "use-grammars.only = ['βeta','rust,go',' x ','','---']"));
    assert(grammar::selected(labels, "βeta", "") && grammar::selected(labels, " x ", ""));
    assert(grammar::selected(labels, "rust,go", "") && grammar::selected(labels, "", ""));
    assert(!grammar::selected(labels, "rust", "") && !grammar::selected(labels, "x", ""));
    assert(!grammar::identifier("βeta") && !grammar::identifier("---"));
    var name: u8[>..] = [];
    name.resize(251, 'x');
    assert(grammar::identifier(name));
    name.push('x');
    assert(!grammar::identifier(name));
    print("Grammar configuration tests passed");
    if arg_count() > 1 {
        var action: u8[>..] = [];
        var names: u8[>..] = [];
        arg(1, action);
        if arg_count() > 2 { arg(2, names); }
        else { names.append("rust,python,javascript,html"); }
        var problem: u8[>..] = [];
        if !grammar::run(action, names, true, problem) { abort(problem); }
    }
}
