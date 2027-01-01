// helix-lsp-types/src/hover.rs. Handle MarkedString, MarkupContent and arrays.
namespace lsp;

import lsp.jsonrpc;

fn markup(value: json::WireNode?, out: u8[>..]&) {
    let source, simple = json::as_string(value);
    if simple { out.append(source); return; }
    let body = rpc::string(value, "value");
    let language = rpc::string(value, "language");
    if language == "markdown" { out.append(body); return; }
    if language.len > 0 { format(out, "\x60\x60\x60", language, "\n"); }
    out.append(body);
    if language.len > 0 { out.append("\n\x60\x60\x60"); }
}

fn hover(result: json::WireNode?, out: u8[>..]&) {
    let contents .= json::member(result, "contents");
    if !rpc::array(contents) { markup(contents, out); return; }
    var item .= rpc::first(contents);
    var first = true;
    while item {
        if !first { out.append("\n\n"); }
        first = false;
        markup(item, out);
        item .= item.next;
    }
}
