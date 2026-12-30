// helix-term/src/handlers/document_links.rs and helix-view/src/document.rs.
// A provider's positions belong to a document. Keep them mapped across edits
// until its next response and retain them while a different split has focus.
namespace svc;

import lsp.pull;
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

fn cancel_links(client: const lsp::Client&, wire: rpc::Transport&, index: i64) {
    let slot = pull_slot(index, client.id);
    if slot < 0 { return; }
    let id = documents[index].links[slot].pending;
    if id > 0 { let _ = rpc::cancel(wire, id); }
    documents[index].links[slot] = LinkState {};
}

fn wake_links(client: lsp::Client&, at: i64) {
    if client.next_links.deadline < 0 || client.next_links.deadline > at { client.next_links.deadline = at; }
}

fn schedule_links(client: lsp::Client&, wire: rpc::Transport&, index: i64, delay: i64 = 0) {
    if !client.links || !client.initialized { return; }
    let slot = pull_slot(index, client.id);
    if slot < 0 { return; }
    cancel_links(client, wire, index);
    let at = rpc::now() + delay;
    documents[index].links[slot].deadline = at;
    wake_links(client, at);
}

fn issue_links(client: lsp::Client&, wire: rpc::Transport&, now: i64) {
    if !client.links || !client.initialized || !event::due(client.next_links, now) { return; }
    for doc, i in documents {
        let slot = pull_slot(i, client.id);
        if slot < 0 { continue; }
        let at = doc.links[slot].deadline;
        if at < 0 { continue; }
        if at > now { wake_links(client, at); continue; }
        if i == foreground && client.version != doc.version {
            documents[i].links[slot].deadline = now + 24;
            wake_links(client, now + 24);
            continue;
        }
        var params: u8[>..] = [];
        lsp::text_document(params, stored(doc.uri));
        params.append("}}");
        let meta = rpc::Request { version: doc.version, context: i + 1, .. };
        let request = rpc::request(wire, lsp_request::DocumentLinkRequest, params, meta);
        documents[i].links[slot] = LinkState { pending: request, .. };
    }
}

fn receive_links(client: const lsp::Client&, r: rpc::Request, value: json::Node?) {
    let index = r.context - 1;
    let slot = pull_slot(index, client.id);
    if slot < 0 || documents[index].links[slot].pending != r.id || documents[index].version != r.version { return; }
    documents[index].links[slot].pending = 0;
    clear_links(client.id, index);
    var starts: i64[>..] = [];
    let text = if index == foreground { buffer.text[..] } else { stored(documents[index].text) };
    if index != foreground { lsp::index_document(text, starts); }
    let lines = if index == foreground { buffer.starts[..] } else { starts[..] };
    let doc = lsp::Document { text, lines, client.encoding };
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
