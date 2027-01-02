// helix-term/src/handlers/diagnostics.rs. A pull belongs to the provider
// and document revision which produced it, independent of editor focus.
namespace svc;

import lsp.documents;

fn pull_slot(index: i64, provider: i64) -> i64 {
    if index < 0 || index >= documents.len || provider <= 0 { return -1; }
    for link, slot in providers(documents[index]) { if link.id == provider { return slot; } }
    -1
}

fn wake_pull(client: lsp::Client&, at: i64) {
    if client.next_pull.deadline < 0 || client.next_pull.deadline > at {
        client.next_pull.deadline = at;
    }
}

fn cancel_pull(client: const lsp::Client&, wire: rpc::Transport&, index: i64) {
    let slot = pull_slot(index, client.id);
    if slot < 0 { return; }
    let state .= providers(documents[index])[slot].pull;
    if state.pending > 0 { let _ = rpc::cancel(wire, state.pending); }
    state.pending = 0;
    state.deadline = -1;
}

fn schedule_pull(client: lsp::Client&, wire: rpc::Transport&, index: i64, delay: i64 = 0,
                 changed: bool = false) {
    if !lsp::offers(client, lsp::Method.DocumentDiagnostic) || !client.initialized { return; }
    let slot = pull_slot(index, client.id);
    if slot < 0 || !lsp::has_feature(providers(documents[index])[slot].features, lsp::Feature.PullDiagnostics) { return; }
    cancel_pull(client, wire, index);
    let now = rpc::now();
    providers(documents[index])[slot].pull.deadline = now + delay;
    wake_pull(client, now + delay);
    if changed && client.inter_file { event::schedule(client.all_pulls, now, 1000); }
}

fn issue_pulls(client: lsp::Client&, wire: rpc::Transport&, now: i64) {
    if !lsp::offers(client, lsp::Method.DocumentDiagnostic) || !client.initialized { return; }
    let all = event::due(client.all_pulls, now);
    if !event::due(client.next_pull, now) && !all { return; }
    for doc, i in documents {
        let slot = pull_slot(i, client.id);
        if slot < 0 || !lsp::has_feature(providers(doc)[slot].features, lsp::Feature.PullDiagnostics) { continue; }
        let state = providers(doc)[slot].pull;
        if !all {
            if state.deadline < 0 { continue; }
            if state.deadline > now { wake_pull(client, state.deadline); continue; }
        }
        // A refresh may arrive before the debounce for didChange. Issue
        // requests only once the server knows about this version.
        if i == foreground && client.version != doc.version {
            providers(documents[i])[slot].pull.deadline = now + 24;
            wake_pull(client, now + 24);
            continue;
        }
        cancel_pull(client, wire, i);
        var params: u8[>..] = [];
        lsp::text_document(params, stored(doc.uri));
        params.push('}');
        if client.identifier.len > 0 {
            params.append(",\"identifier\":");
            json::format_string(params, svc_pool::bytes(client.identifier));
        }
        if state.has_previous {
            params.append(",\"previousResultId\":");
            json::format_string(params, stored(state.previous));
        }
        params.push('}');
        let r = rpc::Request { version: doc.version, subject: i, .. };
        let request = rpc::request(wire, lsp::Method.DocumentDiagnostic, params, r);
        providers(documents[i])[slot].pull.pending = request;
    }
}
