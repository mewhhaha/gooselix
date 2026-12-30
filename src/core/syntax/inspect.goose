// helix-core/src/syntax.rs pretty_print_tree and indent.rs get_scopes.
// A node's field belongs to its parent, so the selected root has no label.
// Anonymous symbols are quoted beside the previous token on the same line.
namespace hx;
import std;
import json;
import core.syntax.layers;
import core.syntax.layer_range;
import core.syntax.tree_sitter;

fn pretty_print_tree(nodes: const ts::Node[:], root: i64, out: u8[>..]&) {
    if root < 0 || root >= nodes.len { return; }
    var stack: i64[>..] = [];
    for i in root..nodes.len {
        let n .= nodes[i];
        while stack.len > 0 && stack[stack.len-1] != n.parent {
            if nodes[stack[stack.len-1]].named { out.push(')'); }
            stack.pop_n(1);
        }
        if i > root && stack.len == 0 { break; }
        if n.named {
            if i > root {
                out.push('\n');
                for _ in stack.len { out.append("  "); }
                if n.field.len > 0 { format(out,n.field,": "); }
            }
            format(out,"(",n.kind);
        } else {
            if i > root || (i+1 < nodes.len && nodes[i+1].parent == root) { out.push(' '); }
            out.push('"');
            for c in n.kind {
                if c == '\\' || c == '"' { out.push('\\'); }
                out.push(c);
            }
            out.push('"');
        }
        stack.push(i);
    }
    while stack.len > 0 {
        if nodes[stack[stack.len-1]].named { out.push(')'); }
        stack.pop_n(1);
    }
}

// Descendant lookup uses the first byte even for a zero-length range.
// At the trailing gap, only the root remains.
fn descendant(nodes: const ts::Node[:], first: i64, past: i64) -> i64 {
    var selected = 0;
    for &n,i in nodes {
        if n.start > first { break; }
        if n.end > first && n.end >= past { selected = i; }
    }
    selected
}

fn get_scopes(language: const u8[:], text: const u8[:], pos: i64, revision: i64,
              out: u8[>..]&) {
    var root = ts::Layer { start:0,end:text.len, .. };
    if language.len <= root.language.cap { root.language.append(language); }
    var nodes: ts::Node[>..] = [];
    out.push('[');
    // Indentation scopes come from the host syntax, including the raw
    // content node around an embedded language.
    if ts::layer_branch(root,ts::no_ranges,text,nodes,pos,revision,1) {
        var path: i64[>..] = [];
        var at = descendant(nodes,pos,pos);
        while at >= 0 { path.push(at); at = nodes[at].parent; }
        for i in path.len {
            if i > 0 { out.append(", "); }
            json::format_string(out,nodes[path[path.len-1-i]].kind);
        }
    }
    out.push(']');
}

fn syntax_languages(language: const u8[:], text: const u8[:], pos: i64, revision: i64,
                    out: u8[>..]&) -> bool {
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    if !ts::layers(language,text,pos,min(text.len,pos+1),revision,layers,spans,true) { return false; }
    var path: i64[>..] = [];
    var i = layer_for_range(layers,spans,pos,pos);
    while i >= 0 { path.push(i); i = layers[i].parent; }
    for j in path.len {
        if j > 0 { out.append(", "); }
        out.append(layers[path[path.len-1-j]].language);
    }
    true
}

fn syntax_subtree(language: const u8[:], text: const u8[:], first: i64, past: i64,
                  revision: i64, out: u8[>..]&) -> bool {
    var layers: ts::Layer[>..] = [];
    var spans: ts::Span[>..] = [];
    if !ts::layers(language,text,first,min(text.len,first+1),revision,layers,spans,true) { return false; }
    var layer = layer_for_range(layers,spans,first,past);
    var nodes: ts::Node[>..] = [];
    while layer >= 0 {
        let item = layers[layer];
        layer = item.parent;
        nodes.clear();
        // Keep host and injected syntax separate. On a large document only
        // ask for the branch at the selection, then its chosen subtree.
        var a = item.start;
        var b = item.end;
        if b-a > 65536 {
            if !ts::layer_branch(item,spans,text,nodes,first,revision,1) { continue; }
            let root = descendant(nodes,first,past);
            a = nodes[root].start;
            b = nodes[root].end;
            nodes.clear();
        }
        if !ts::layer_nodes(item,spans,text,nodes,a,b,revision) { continue; }
        pretty_print_tree(nodes,descendant(nodes,first,past),out);
        return true;
    }
    false
}
