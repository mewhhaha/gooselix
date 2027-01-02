// helix-term/src/handlers/completion/resolve.rs. Hold a prospective
// selection for 150 ms. One in-flight request can also satisfy acceptance.
namespace svc;

import lsp.filter;
import lsp.path;
import lsp_types.hover;

fn resolved_contents(item: json::WireNode?) -> bool {
    if rpc::string(item, "detail").len == 0 { return false; }
    let docs .= json::member(item, "documentation");
    if rpc::text(docs).len == 0 && rpc::string(docs, "value").len == 0 { return false; }
    let edits .= json::member(item, "additionalTextEdits");
    rpc::array(edits) && rpc::first(edits) != null
}

fn preview_resolution(index: i64, item: Item) {
    if item.resolved { return; }
    // Returning to the request already on the wire cancels a queued
    // replacement without restarting the current request.
    if item.pending > 0 { cancel_resolution(); return; }
    if menu.resolve_index == index { return; }
    for c in connections {
        if c.client.id != item.provider || !c.client.initialized || !c.client.resolve_completion { continue; }
        menu.resolve_index = index;
        event::schedule(menu.resolve_due, rpc::now(), 150);
        return;
    }
}

fn poll_resolution(now: i64) {
    if !event::due(menu.resolve_due, now) { return; }
    let index = menu.resolve_index;
    menu.resolve_index = -1;
    if index < 0 || index >= menu_count() || menu.version != buffer.version { return; }
    let item = menu_item(index);
    if item.kind != ItemKind.Completion || item.row != 0 || item.resolved || item.pending > 0 { return; }
    for c in connections {
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            if r.method != lsp::Method.ResolveCompletionItem || r.purpose != rpc::Purpose.Automatic { i++; continue; }
            let old = r.subject;
            if old < menu_count() && menu_item(old).provider == c.client.id && menu_item(old).pending == r.id {
                set_pending(old, 0);
            }
            let _ = rpc::cancel(c.wire, r.id);
        }
    }
    for c in connections {
        if c.client.id != item.provider || !c.client.initialized || !c.client.resolve_completion { continue; }
        let meta = rpc::Request { cursor: item.index, version: buffer.version, purpose: rpc::Purpose.Automatic, subject: index, .. };
        let request = rpc::request(c.wire, lsp::Method.ResolveCompletionItem, completion_payload(item), meta);
        if request > 0 { set_pending(index, request); }
        else { mark_resolved(index); }
        return;
    }
}

fn resolved_preview(c: Connection, r: rpc::Request, value: json::WireNode?) {
    let index = r.subject;
    if index < 0 || index >= menu_count() || menu.version != r.version { return; }
    let old = menu_item(index);
    if old.pending != r.id || old.provider != c.client.id { return; }
    set_pending(index, 0);
    mark_resolved(index);
    if old.completion_queue < 0 || old.completion_queue >= completion_queues.len { return; }
    let queue .= completion_queues[old.completion_queue];
    let options = svc_pool::view(completion_items, queue.items);
    if old.completion_option < 0 || old.completion_option >= options.len { return; }
    let option .= options[old.completion_option];
    option.resolved = true;
    let label = rpc::string(value, "label");
    if label.len == 0 { return; }
    // Menu::replace_option preserves the selection and match order. A
    // resolved color or deprecation tag can change the visible item even
    // when the server keeps its label. Only send a changed row to the UI.
    var data: u8[>..] = [];
    var next = cache_option(data, value, label, queue.data.len, true);
    let changed = next.kind != option.kind || cached_field(queue, option.label) != label;
    if !svc_pool::reserve(completion_data, queue.data, queue.data.len + data.len, unix::document_limit()) { return; }
    svc_pool::append(completion_data, queue.data, data);
    if changed {
        var last = LabelWidth {};
        let cells, _ = option_width(svc_pool::view(completion_data, queue.data), next.label, last);
        next.cells = cells;
    } else { next.cells = option.cells; }
    measure_option(queue.widths, option, false);
    measure_option(queue.widths, next, true);
    option = next;
    if !menu.paged { menu.styles[index] = next.style; }
    if changed { menu.revision += 1; }
    if changed && !menu.paged {
        result.completion = true;
        result.completion_row = index;
        result.menu.clear();
        append_label(label);
        let kind = lsp::completion_kind(next.kind);
        if kind.len > 0 { format(result.menu, "\t", kind); }
    }
    event::request_redraw(redraw);
}

// A redraw or another status update should not decode the same option
// again. Resolution can change the documentation without touching the
// label, so both the menu revision and the resolved flag identify it.
root struct CompletionDocumentation {
    revision: i64 = -1, index: i64 = -1, resolved: bool = false, shown: bool = false,
    text: u8[>..] = [],
}
var option_docs = CompletionDocumentation {};

// Paths carry cached mode bits. Words and placeholder choices have no docs.
fn completion_documentation(index: i64, out: u8[>..]&) -> bool {
    if index < 0 || index >= menu_count() || menu.version != buffer.version { return false; }
    let item = menu_item(index);
    if item.kind != ItemKind.Completion { return false; }
    if item.row == 2 { return path_documentation(item, completion_payload(item), out); }
    if item.row != 0 { return false; }
    if option_docs.revision == menu.revision && option_docs.index == index && option_docs.resolved == item.resolved {
        preview_resolution(index, item);
        out.append(option_docs.text);
        return option_docs.shown;
    }
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let value, err = json::parse(completion_payload(item), parsed, decoded);
    if err.len > 0 { return false; }
    if resolved_contents(value) { mark_resolved(index); }
    preview_resolution(index, menu_item(index));
    // An empty answer still opens the panel.
    let detailed = rpc::nonnull(json::member(value, "detail"));
    let start = out.len;
    if detailed {
        let detail = rpc::string(value, "detail");
        format(out, "\x60\x60\x60", buffer.language, "\n", detail, "\n\x60\x60\x60");
    }
    let doc .= json::member(value, "documentation");
    let shown = detailed || rpc::nonnull(doc);
    if rpc::nonnull(doc) {
        if detailed { out.push('\n'); }
        lsp::markup(doc, out);
    }
    if out.len - start <= 262144 {
        option_docs.revision = menu.revision;
        option_docs.index = index;
        option_docs.resolved = menu_item(index).resolved;
        option_docs.shown = shown;
        option_docs.text.clear();
        option_docs.text.append(out[start..]);
    }
    shown
}
