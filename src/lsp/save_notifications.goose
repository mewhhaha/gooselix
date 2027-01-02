// helix-view/src/document.rs::save_impl. An asynchronous write reports the
// UTF-8 snapshot passed to the writer, even after subsequent unsaved edits.
// The original document and provider identities survive focus changes.
namespace svc;

import lsp.connections;

struct SaveNotice {
    token: i64, document: i64,
    providers: svc_pool::Span = svc_pool::Span {},
    text: svc_pool::Span = svc_pool::Span {}, has_text: bool = false,
}

var save_notices: SaveNotice[>..] = [];
var next_notice: i64 = 1;

fn writing(file: const u8[:], text: const u8[:]) -> i64 {
    let index = document_index(file);
    if index < 0 || !documents[index].servers { return 0; }
    var notice = SaveNotice { token: next_notice, document: index, .. };
    var enabled = false;
    var include_text = false;
    for c in connections {
        let slot = pull_slot(index, c.client.id);
        if slot < 0 || !c.client.initialized || !c.client.send_save { continue; }
        svc_pool::push(svc_pool::integer_pool, notice.providers, c.client.id);
        enabled = true;
        if c.client.save_text { include_text = true; }
    }
    if !enabled { return 0; }
    if index == foreground { for c in connections { send_changes(c); } }
    // Reuse a queued full change if it has exactly the saved revision.
    if include_text { notice.has_text = rpc::store_text(notice.text, text); }
    save_notices.push(notice);
    next_notice++;
    notice.token
}

fn wrote(token: i64, success: bool) {
    if token == 0 { return; }
    for job, i in save_notices {
        if job.token != token { continue; }
        let doc = documents[job.document];
        if success && doc.servers {
            for c in connections {
                if !associated(doc, c.client.id) || !contains(svc_pool::ints(job.providers), c.client.id) { continue; }
                if c.client.save_text && !job.has_text { continue; }
                let text = svc_pool::view(rpc::text_pool, job.text);
                let _ = lsp::notify_save(c.client, c.wire, stored(doc.uri), text, job.text);
            }
        }
        svc_pool::release(svc_pool::integer_pool, save_notices[i].providers);
        rpc::release_text(save_notices[i].text);
        save_notices[i] = save_notices[save_notices.len - 1];
        save_notices.pop_n(1);
        return;
    }
}

// Drop notices on close or revoked trust, before a document slot is reused.
fn discard_notices(index: i64 = -1) {
    var count = 0;
    for job, i in save_notices {
        if index < 0 || index == job.document {
            svc_pool::release(svc_pool::integer_pool, save_notices[i].providers);
            rpc::release_text(save_notices[i].text);
            continue;
        }
        save_notices[count] = job;
        count++;
    }
    save_notices.pop_n(save_notices.len - count);
}

// An editor save produces one watcher event. didCreateFiles is
// reserved for explicit resource operations in the workspace.
fn file_written(path: const u8[:], created: bool = false) {
    file_event(path, if created { lsp::FileChange.Created } else { lsp::FileChange.Changed });
}
