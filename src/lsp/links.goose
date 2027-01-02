// helix-term/src/commands.rs goto_file_impl and resolve_document_link_request.
namespace svc;

import lsp.connections;
import dictionary;

namespace req = lsp_request;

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
var link_batch: i64 = 0;
var link_requests: LinkRequest[>..] = [];
var link_targets: u8[>..] = [];
var link_next = 0;
var link_ready = 0;

fn reset_link_requests() {
    link_requests.clear();
    link_targets.clear();
    link_next = 0;
    link_ready = 0;
}

fn request_link(link: DocumentLink, split: tui::Split) {
    for c in connections {
        if c.client.id != link.provider || !c.client.initialized || !c.client.resolve_link { continue; }
        let meta = rpc::Request { cursor: link_batch, context: link_requests.len, .. };
        let payload = link_data[link.a..link.b];
        if rpc::request(c.wire, req::DocumentLinkResolve, payload, meta) > 0 {
            link_requests.push(LinkRequest { batch: link_batch, provider: link.provider, split: split, .. });
        }
        break;
    }
}

fn document_links(ranges: const hx::Range[:], split: tui::Split, matched: bool[>..]&, urls: u8[>..]&) {
    matched.clear();
    matched.resize(ranges.len, false);
    urls.clear();
    if links.len == 0 { return; }
    var seen = dictionary<const u8[:], bool> {};
    var unresolved = dictionary<LinkKey, bool> {};
    var requests: DocumentLink[>..] = [];
    link_batch++;
    for r, i in ranges {
        let start = hx::lo(r);
        let end = hx::hi(r);
        for at in ordered_links(foreground) {
            let link = links[at];
            if (if start == end { start < link.start } else { end <= link.start }) { break; }
            if start >= link.end { continue; }
            matched[i] = true;
            if link.resolved {
                let target = link_data[link.a..link.b];
                if seen.insert(target, true) { urls.append(target); urls.push(0); }
            } else if unresolved.insert(LinkKey { link.provider, link.start, link.end }, true) {
                requests.push(link);
            }
        }
    }
    for link in requests { request_link(link, split); }
}

fn resolved_link(r: rpc::Request, target: const u8[:]) {
    if r.context < 0 || r.context >= link_requests.len { return; }
    let item .= link_requests[r.context];
    if item.batch != r.cursor || item.provider == 0 { return; }
    item.provider = 0;
    if target.len == 0 || find(target, "\x00") >= 0 { return; }
    item.a = link_targets.len;
    link_targets.append(target);
    item.b = link_targets.len;
}

fn link_provider_running(id: i64) -> bool {
    for c in connections {
        if c.client.id == id && c.client.initialized && c.wire.handle > 0 { return true; }
    }
    false
}

fn poll_links() {
    if busy() || link_requests.len == 0 { return; }
    while link_next < link_requests.len {
        if link_next == link_ready {
            let batch = link_requests[link_next].batch;
            var end = link_next;
            while end < link_requests.len && link_requests[end].batch == batch {
                let id = link_requests[end].provider;
                if id > 0 && link_provider_running(id) { return; }
                end++;
            }
            var seen = dictionary<const u8[:], bool> {};
            for i in link_next..end {
                let item .= link_requests[i];
                if item.a < item.b && !seen.insert(link_targets[item.a..item.b], true) { item.b = item.a; }
            }
            link_ready = end;
        }
        let item = link_requests[link_next];
        link_next++;
        if item.a == item.b { continue; }
        result.url.append(link_targets[item.a..item.b]);
        result.split = item.split;
        event::request_redraw(redraw);
        break;
    }
    if link_next == link_requests.len { reset_link_requests(); }
}
