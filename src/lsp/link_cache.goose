// helix-term/src/handlers/document_links.rs and helix-view/src/document.rs.
// A provider's positions belong to a document. Keep them mapped across edits
// until its next response and retain them while a different split has focus.
namespace svc;

import lsp.document_requests;
import core.transaction;

struct DocumentLink {
    provider: i64, document: i64, start: i64, end: i64,
    a: i64, b: i64, resolved: bool,
}
var links: DocumentLink[>..] = [];
var link_data: u8[>..] = [];
var link_order: i64[>..] = [];
var link_dirty = false;

fn clear_links(provider: i64 = -1, document: i64 = -1) {
    var count = 0;
    var size = 0;
    for i in links.len {
        var item = links[i];
        if (provider < 0 || item.provider == provider) && (document < 0 || item.document == document) {
            link_dirty = true;
            continue;
        }
        let length = item.b - item.a;
        if item.a > size { link_data[size..size + length].move_from(link_data[item.a..item.b]); }
        item.a = size;
        size += length;
        item.b = size;
        links[count] = item;
        count++;
    }
    links.pop_n(links.len - count);
    link_data.resize(size, 0);
}

// A secondary index preserves insertion order for compaction and stable ties.
fn ordered_links(document: i64) -> const i64[:] {
    if link_dirty {
        link_order.clear();
        for i in links.len { link_order.push(i); }
        sort(link_order) { i, j =>
            let a = links[i];
            let b = links[j];
            if a.document != b.document { a.document < b.document }
            else if a.start != b.start { a.start < b.start }
            else { a.end < b.end || (a.end == b.end && i < j) }
        };
        link_dirty = false;
    }
    var a = 0;
    var b = link_order.len;
    while a < b {
        let p = (a + b) / 2;
        if links[link_order[p]].document < document { a = p + 1; }
        else { b = p; }
    }
    while b < link_order.len && links[link_order[b]].document == document { b++; }
    link_order[a..b]
}

fn document_link_ranges(index: i64, out: hx::Range[>..]&) {
    out.clear();
    if index < 0 { return; }
    for i in ordered_links(index) {
        let link = links[i];
        if link.start >= link.end { continue; }
        if out.len > 0 && out[out.len - 1].head >= link.start {
            out[out.len - 1].head = max(out[out.len - 1].head, link.end);
        } else { out.push(hx::range(link.start, link.end)); }
    }
}

fn map_links(index: i64, old: const u8[:], transaction: const hx::Transaction&) {
    var mapping = hx::Mapping {};
    var changed = false;
    for i in ordered_links(index) {
        let item .= links[i];
        item.start = hx::map_endpoint(old, transaction, mapping, item.start, hx::Assoc.After);
        var right = mapping;
        item.end = hx::map_endpoint(old, transaction, right, item.end, hx::Assoc.After);
        changed = true;
    }
    if changed { link_dirty = true; }
}

fn receive_links(client: const lsp::Client&, r: rpc::Request, value: json::Node?) {
    let index = r.context - 1;
    let slot = pull_slot(index, client.id);
    if slot < 0 || providers(documents[index])[slot].details.links != r.id || documents[index].version != r.version { return; }
    providers(documents[index])[slot].details.links = 0;
    clear_links(client.id, index);
    var starts: i64[>..] = [];
    let doc = document_snapshot(index, client.encoding, starts);
    var link .= rpc::first(value);
    while link {
        let span = lsp::lsp_range_to_range(doc, lsp::read_range(json::member(link, "range")));
        let target = rpc::string(link, "target");
        let resolved = target.len > 0;
        if span.anchor >= 0 && span.head >= span.anchor && find(target, "\x00") < 0 {
            let at = link_data.len;
            if resolved { link_data.append(target); }
            else { rpc::value(link_data, link); }
            links.push(DocumentLink { client.id, index, span.anchor, span.head, at, link_data.len, resolved });
            link_dirty = true;
        }
        link .= link.next;
    }
    event::request_redraw(redraw);
}
