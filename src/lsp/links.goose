// helix-term/src/commands.rs goto_file_impl and resolve_document_link_request.
namespace svc;

import lsp.connections;

namespace req = lsp_request;

struct DocumentLink {
    provider: i64, version: i64, start: i64, end: i64,
    a: i64, b: i64, resolved: bool,
}
var links: DocumentLink[>..] = [];
var link_data: u8[>..] = [];

fn clear_links(provider: i64 = -1) {
    var count = 0;
    var size = 0;
    for i in links.len {
        var item = links[i];
        if provider < 0 || item.provider == provider { continue; }
        let length = item.b - item.a;
        if item.a > size {
            for j in length { link_data[size + j] = link_data[item.a + j]; }
        }
        item.a = size;
        size += length;
        item.b = size;
        links[count] = item;
        count++;
    }
    links.pop_n(links.len - count);
    link_data.resize(size, 0);
}

fn receive_links(c: Connection, value: json::Node?) {
    clear_links(c.client.id);
    var link .= rpc::first(value);
    while link {
        let span = lsp::lsp_range_to_range(current_document(c), lsp::read_range(json::member(link, "range")));
        let target = rpc::string(link, "target");
        let resolved = target.len > 0;
        if span.anchor >= 0 && span.head > span.anchor && (resolved || c.client.resolve_link) {
            let at = link_data.len;
            if resolved { link_data.append(target); }
            else { rpc::value(link_data, link); }
            links.push(DocumentLink { c.client.id, buffer.version, span.anchor, span.head, at, link_data.len, resolved });
        }
        link .= link.next;
    }
}

fn open_link(target: const u8[:], split: i64) {
    var path: u8[>..] = [];
    if target.len == 0 { status("Document link has no target", event::Severity.Warning); }
    else if lsp::decode_uri(target, path) {
        result.split = split;
        jump(path, 0, 0);
    } else { show("Document link", target); }
}

fn document_link(start: i64, end: i64, split: i64 = 0) -> bool {
    for link in links {
        if link.version != buffer.version || start >= link.end ||
           (if start == end { start < link.start } else { end <= link.start }) { continue; }
        var data: u8[>..] = [];
        data.append(link_data[link.a..link.b]);
        if link.resolved { open_link(data, split); return true; }
        for c in connections {
            if c.client.id == link.provider && c.client.initialized {
                let meta = rpc::Request { version: buffer.version, context: split, .. };
                return rpc::request(c.wire, req::DocumentLinkResolve, data, meta) > 0;
            }
        }
    }
    false
}
