// The link and color providers share the same per-document scheduling
// rules. Coalesce edits for 250ms and wait for didChange before dispatch.
namespace svc;

import lsp.pull;

var show_colors = true;

fn cancel_details(client: const lsp::Client&, wire: rpc::Transport&, index: i64) {
    let slot = pull_slot(index, client.id);
    if slot < 0 { return; }
    let query = providers(documents[index])[slot].details;
    if query.links > 0 { let _ = rpc::cancel(wire, query.links); }
    if query.colors > 0 { let _ = rpc::cancel(wire, query.colors); }
    providers(documents[index])[slot].details = DocumentRequests {};
}

fn wake_details(client: lsp::Client&, at: i64) {
    if client.next_details.deadline < 0 || client.next_details.deadline > at { client.next_details.deadline = at; }
}

fn schedule_details(client: lsp::Client&, wire: rpc::Transport&, index: i64, delay: i64 = 0) {
    if !client.initialized || (!client.links && !(client.colors && show_colors)) { return; }
    let slot = pull_slot(index, client.id);
    if slot < 0 { return; }
    cancel_details(client, wire, index);
    let at = rpc::now() + delay;
    providers(documents[index])[slot].details = DocumentRequests { deadline: at, need_links: client.links,
                                                       need_colors: client.colors && show_colors, .. };
    wake_details(client, at);
}

fn refresh_colors(client: lsp::Client&, wire: rpc::Transport&) {
    if !client.initialized || !client.colors { return; }
    let now = rpc::now();
    for i in documents.len {
        let slot = pull_slot(i, client.id);
        if slot < 0 { continue; }
        let query .= providers(documents[i])[slot].details;
        if query.colors > 0 { let _ = rpc::cancel(wire, query.colors); }
        query.colors = 0;
        query.need_colors = show_colors;
        if show_colors && query.deadline < 0 { query.deadline = now; wake_details(client, now); }
    }
}

fn issue_details(client: lsp::Client&, wire: rpc::Transport&, now: i64) {
    if !client.initialized || !event::due(client.next_details, now) { return; }
    for doc, i in documents {
        let slot = pull_slot(i, client.id);
        if slot < 0 { continue; }
        let query = providers(doc)[slot].details;
        if query.deadline < 0 { continue; }
        if query.deadline > now { wake_details(client, query.deadline); continue; }
        if i == foreground && client.version != doc.version {
            providers(documents[i])[slot].details.deadline = now + 24;
            wake_details(client, now + 24);
            continue;
        }
        var params: u8[>..] = [];
        lsp::text_document(params, stored(doc.uri));
        params.append("}}");
        let meta = rpc::Request { version: doc.version, context: i + 1, .. };
        var next = query;
        next.deadline = -1;
        if query.need_links { next.links = rpc::request(wire, lsp_request::DocumentLinkRequest, params, meta); }
        if query.need_colors { next.colors = rpc::request(wire, lsp_request::DocumentColor, params, meta); }
        next.need_links = false;
        next.need_colors = false;
        providers(documents[i])[slot].details = next;
    }
}
