// helix-lsp-types/src/lib.rs::WorkspaceEdit. The editor applies one change
// at a time, so reject a malformed edit as a whole before the first of them.
namespace lsp;

import lsp_types.lib;
import lsp_types.window;

fn has_url(record: json::WireNode?, key: const u8[:]) -> bool {
    rpc::string_field(json::member(record, key), true)
}

fn text_edits(list: json::WireNode?) -> bool {
    if !rpc::array(list) { return false; }
    var item .= rpc::first(list);
    while item {
        let span .= json::member(item, "range");
        if !rpc::string_field(json::member(item, "newText"), true) || !rpc::layout(span, 2) ||
           !show_position(rpc::field(span, "start", 0)) || !show_position(rpc::field(span, "end", 1)) { return false; }
        item .= item.next;
    }
    true
}

fn text_document_edit(change: json::WireNode?) -> bool {
    let document .= json::member(change, "textDocument");
    let version .= json::member(document, "version");
    if !has_url(document, "uri") || !text_edits(json::member(change, "edits")) { return false; }
    if !rpc::nonnull(version) { return true; }
    let n, ok = json::as_i64(version);
    ok && n >= -2147483648 && n <= 2147483647
}

fn resource_options(options: json::WireNode?, first: const u8[:], second: const u8[:]) -> bool {
    !rpc::nonnull(options) || (rpc::object(options) && rpc::bool_field(json::member(options, first)) &&
                               rpc::bool_field(json::member(options, second)))
}

fn resource_operation(change: json::WireNode?) -> bool {
    let kind = rpc::string(change, "kind");
    let options .= json::member(change, "options");
    if kind == "create" { return has_url(change, "uri") && resource_options(options, "overwrite", "ignoreIfExists"); }
    if kind == "rename" {
        return has_url(change, "oldUri") && has_url(change, "newUri") &&
               resource_options(options, "overwrite", "ignoreIfExists");
    }
    kind == "delete" && has_url(change, "uri") && resource_options(options, "recursive", "ignoreIfNotExists")
}

fn workspace_edit(edit: json::WireNode?) -> bool {
    if !rpc::object(edit) { return false; }
    let files .= json::member(edit, "changes");
    if rpc::nonnull(files) {
        if !rpc::object(files) { return false; }
        var file .= rpc::first(files);
        while file {
            if !text_edits(file) { return false; }
            file .= file.next;
        }
    }
    let documents .= json::member(edit, "documentChanges");
    if !rpc::nonnull(documents) { return true; }
    if !rpc::array(documents) { return false; }
    var change .= rpc::first(documents);
    while change {
        if !resource_operation(change) && !text_document_edit(change) { return false; }
        change .= change.next;
    }
    true
}
