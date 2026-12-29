// helix-term/src/commands/typed.rs -- Tree-sitter inspection commands.
namespace editor;
import std;
import json;
import core.syntax;
import core.syntax.layers;
import core.syntax.tree_sitter;
import core.syntax.query_result;
import core.selection;
import view.editor;
import term.commands.typed;

fn pretty_tree(nodes: const ts::Node[:], root: i64, out: u8[>..]&) {
    var stack: i64[>..] = [];
    for i in root..nodes.len {
        let n = nodes[i];
        while stack.len > 0 && stack[stack.len-1] != n.parent {
            out.push(')');
            let _ = stack.pop();
        }
        if i > root && stack.len == 0 { break; }
        if i > root { out.push('\n'); }
        for _ in stack.len { out.append("  "); }
        if n.field.len > 0 { format(out,n.field,": "); }
        if !n.named { json::format_string(out,n.kind); }
        else { format(out,"(",n.kind); stack.push(i); }
    }
    for _ in stack.len { out.push(')'); }
}

fn inspect_syntax(e: Editor&, command: const u8[:]) {
    let pos = cursor(e);
    let r = e.ranges[e.primary];
    let language = syntax::language_name(e.docs[e.doc].language);
    ts::activate(language);
    var out: u8[>..] = [];
    if command == "tree-sitter-layers" {
        var layers: ts::Layer[>..] = [];
        var spans: ts::Span[>..] = [];
        let _ = ts::layers(language,e.text,pos,pos+1,e.docs[e.doc].revision,layers,spans);
        for layer in layers {
            if layer.start <= pos && pos <= layer.end {
                if out.len > 0 { out.append(", "); }
                out.append(layer.language);
            }
        }
        if out.len == 0 { fail(e,"Syntax information is not available"); }
        else { message(e,out); }
    } else if command == "tree-sitter-highlight-name" {
        let captures = ts::captures(e.text,"highlights");
        for item in captures {
            if item.start <= pos && pos < item.end {
                if out.len > 0 { out.append(", "); }
                out.append(item.name);
            }
        }
        message(e,if out.len > 0 { out[..] } else { "No highlight at cursor" });
    } else {
        let nodes = ts::nodes(e.text);
        if nodes.len == 0 { fail(e,"Syntax information is not available"); return; }
        if command == "tree-sitter-subtree" {
            var selected = 0;
            for n,i in nodes { if n.start <= hx::lo(r) && n.end >= hx::hi(r) { selected = i; } }
            pretty_tree(nodes,selected,out);
            show_popup(e,"Syntax tree",out);
        } else {
            for n in nodes {
                if n.start <= pos && n.end > pos {
                    if out.len > 0 { out.append(", "); }
                    json::format_string(out,n.kind);
                }
            }
            show_popup(e,"Scopes",out);
        }
    }
}
