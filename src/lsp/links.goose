// helix-term/src/commands.rs goto_file_impl and resolve_document_link_request.
namespace svc;

import lsp.connections;
import dictionary;


// File and URL targets from a single command are returned in selection order
// and, within a selection, in the document's stable (start, end) order.
// Resolving a target can outlive a buffer switch caused by an earlier link.
struct LinkKey { provider: i64, start: i64, end: i64 }
fn hash(k: LinkKey) -> u64 {
    hash_mix((k.provider as u64) ^ hash_mix((k.start as u64) ^ hash_mix(k.end as u64)))
}

struct LinkRequest {
    batch: i64, provider: i64, split: tui::Split,
    a: i64 = 0, b: i64 = 0,
}
root struct LinkResolution {
    batch: i64 = 0,
    requests: LinkRequest[>..] = [],
    targets: u8[>..] = [],
    next: i64 = 0,
    ready: i64 = 0,
}
var resolution = LinkResolution {};

fn reset_link_requests() {
    resolution.requests.clear();
    resolution.targets.clear();
    resolution.next = 0;
    resolution.ready = 0;
}

fn request_link(link: DocumentLink, split: tui::Split) {
    for c in connections {
        if c.client.id != link.provider || !c.client.initialized || !c.client.resolve_link { continue; }
        let meta = rpc::Request { subject: resolution.requests.len, cursor: resolution.batch, .. };
        let payload = link_cache.data[link.a..link.b];
        if rpc::request(c.wire, lsp::Method.DocumentLinkResolve, payload, meta) > 0 {
            resolution.requests.push(LinkRequest { batch: resolution.batch, provider: link.provider, split: split, .. });
        }
        break;
    }
}

fn document_links(ranges: const hx::Range[:], split: tui::Split, matched: bool[>..]&, urls: u8[>..]&) {
    matched.clear();
    matched.resize(ranges.len, false);
    urls.clear();
    if link_cache.rows.len == 0 { return; }
    var seen = dictionary<const u8[:], bool> {};
    var unresolved = dictionary<LinkKey, bool> {};
    var requests: DocumentLink[>..] = [];
    resolution.batch++;
    for r, i in ranges {
        let start = hx::lo(r);
        let end = hx::hi(r);
        for at in ordered_links(foreground) {
            let link = link_cache.rows[at];
            if (if start == end { start < link.start } else { end <= link.start }) { break; }
            if start >= link.end { continue; }
            matched[i] = true;
            if link.resolved {
                let target = link_cache.data[link.a..link.b];
                if seen.insert(target, true) { urls.append(target); urls.push(0); }
            } else if unresolved.insert(LinkKey { link.provider, link.start, link.end }, true) {
                requests.push(link);
            }
        }
    }
    for link in requests { request_link(link, split); }
}

fn resolved_link(r: rpc::Request, target: const u8[:]) {
    if r.subject < 0 || r.subject >= resolution.requests.len { return; }
    let item .= resolution.requests[r.subject];
    if item.batch != r.cursor || item.provider == 0 { return; }
    item.provider = 0;
    if target.len == 0 || find(target, "\x00") >= 0 { return; }
    item.a = resolution.targets.len;
    resolution.targets.append(target);
    item.b = resolution.targets.len;
}

fn link_provider_running(id: i64) -> bool {
    for c in connections {
        if c.client.id == id && c.client.initialized && c.wire.handle > 0 { return true; }
    }
    false
}

fn poll_links() {
    if busy() || resolution.requests.len == 0 { return; }
    while resolution.next < resolution.requests.len {
        if resolution.next == resolution.ready {
            let batch = resolution.requests[resolution.next].batch;
            var end = resolution.next;
            while end < resolution.requests.len && resolution.requests[end].batch == batch {
                let id = resolution.requests[end].provider;
                if id > 0 && link_provider_running(id) { return; }
                end++;
            }
            var seen = dictionary<const u8[:], bool> {};
            for i in resolution.next..end {
                let item .= resolution.requests[i];
                if item.a < item.b && !seen.insert(resolution.targets[item.a..item.b], true) { item.b = item.a; }
            }
            resolution.ready = end;
        }
        let item = resolution.requests[resolution.next];
        resolution.next++;
        if item.a == item.b { continue; }
        result.url.append(resolution.targets[item.a..item.b]);
        result.split = item.split;
        event::request_redraw(redraw);
        break;
    }
    if resolution.next == resolution.requests.len { reset_link_requests(); }
}
