// helix-lsp-types/src/document_symbols.rs. Both flat SymbolInformation and
// hierarchical DocumentSymbol responses use these names and target ranges.
namespace lsp;

import lsp.lib;

fn symbol_kind(kind: i64) -> const u8[:] {
    let labels: const u8[:][27] = [
        "", "file", "module", "namespace", "package", "class", "method", "property", "field",
        "construct", "enum", "interface", "function", "variable", "constant", "string", "number",
        "boolean", "array", "object", "key", "null", "enummem", "struct", "event", "operator",
        "typeparam"
    ];
    if kind <= 0 || kind >= labels.len { return ""; }
    labels[kind]
}

fn read_symbol(node: json::WireNode?, uri: const u8[:]) -> const u8[:], const u8[:], const u8[:], Location {
    let location .= json::member(node, "location");
    let target = if location != null { read_location(location) }
        else { Location { uri, read_range(json::member(node, "selectionRange")) } };
    return rpc::string(node, "name"), symbol_kind(rpc::integer(node, "kind")),
           rpc::string(node, "containerName"), target;
}

fn each_symbol<F>(items: json::WireNode?, uri: const u8[:]) {
    each_symbol_node(items) { node =>
        let name, kind, container, target = read_symbol(node, uri);
        F(name, kind, container, target);
    };
}

fn each_symbol_node<F>(items: json::WireNode?) {
    var parents: json::WireNode?[>..<] = [];
    var node .= rpc::first(items);
    while node {
        F(node);
        let child .= rpc::first(json::member(node, "children"));
        if child {
            parents.push(node.next);
            node .= child;
        } else {
            node .= node.next;
            while node == null && parents.len > 0 { node .= parents.pop(); }
        }
    }
}
