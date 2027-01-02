// Workspace edits are validated here and applied by view/workspace_edit.
// Formatting results become a transaction on the document that asked.
namespace svc;

import lsp.connections;
import lsp.text_edits;
import lsp_types.completion;
import lsp_types.workspace_edit;
import platform.linux;

// Wait for the editor to apply the changes before acknowledging an inbound
// workspace/applyEdit. If a code action also supplied a command, submit it
// only after the resulting didChange/didOpen notifications are queued.
root struct PreparedCommand {
    payload: u8[>..] = [],
    provider: i64 = 0,
}
var prepared_command = PreparedCommand {};

// ApplyEditError. The first failure ends the edit. Changes before it stay
// applied, as promised by the "abort" failure handling sent at startup.
root struct EditFailure {
    reason: u8[>..] = [],
    change: i64 = -1,
}
var edit_failure = EditFailure {};

fn edits_applied(ok: bool) {
    if result.workspace_provider > 0 {
        var parsed: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let id, _ = json::parse(result.workspace_id, parsed, decoded);
        for c in connections {
            if c.client.id != result.workspace_provider || c.wire.handle <= 0 { continue; }
            var answer: u8[>..] = [];
            format(answer, "{\"applied\":", if ok { "true" } else { "false" });
            if !ok {
                answer.append(",\"failureReason\":");
                json::format_string(answer, if edit_failure.reason.len > 0 { edit_failure.reason[..] }
                                            else { "Editor could not apply workspace edit" });
                if edit_failure.change >= 0 { format(answer, ",\"failedChange\":", edit_failure.change); }
            }
            answer.push('}');
            let _ = rpc::reply(c.wire, id, answer);
            break;
        }
        result.workspace_provider = 0;
        result.workspace_id.clear();
    }
    if result.command_provider > 0 {
        prepared_command.payload.clear();
        prepared_command.payload.append(result.after_command);
        prepared_command.provider = result.command_provider;
    }
    result.command_provider = 0;
    result.after_command.clear();
}

// UrlConversionError. Only local paths can name a document.
fn uri_error(target: const u8[:], out: u8[>..]&) {
    let scheme = uri::scheme(target);
    if scheme == "file" { format(out, "unable to convert URL to file path: ", target); }
    else { format(out, "unsupported scheme '", scheme, "' in URL ", target); }
}

fn send_prepared_command() {
    if prepared_command.provider == 0 { return; }
    for c in connections {
        if c.client.id != prepared_command.provider || c.wire.handle <= 0 { continue; }
        send_changes(c);
        let _ = rpc::request(c.wire, lsp::Method.ExecuteCommand, prepared_command.payload);
        break;
    }
    prepared_command.provider = 0;
    prepared_command.payload.clear();
}

fn changed_size(length: i64, changes: const diff::Change[:]) -> i64 {
    var size = length;
    for h in changes { size += (h.b - h.a) - (h.end - h.start); }
    size
}

fn apply_to_text(input: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:],
                 out: u8[>..]&) -> bool {
    var starts: i64[>..] = [];
    lsp::index_document(input, starts);
    let doc = lsp::Document { input, starts, encoding };
    var changes: diff::Change[>..] = [];
    var replacement: u8[>..] = [];
    lsp::generate_transaction_from_edits(doc, edits, changes, replacement);
    if changed_size(input.len, changes) > unix::document_limit() { return false; }
    var last = 0;
    for h in changes {
        out.append(input[last..h.start]);
        out.append(replacement[h.a..h.b]);
        last = h.end;
    }
    out.append(input[last..]);
    true
}

fn hidden_edits(file: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:]) -> bool {
    var original: u8[>..] = [];
    var updated: u8[>..] = [];
    if !cached_text(file, original) || !apply_to_text(original, encoding, edits, updated) { return false; }
    if original == updated { return true; }
    result.file.append(file);
    result.original.append(original);
    result.updated.append(updated);
    event::request_redraw(redraw);
    true
}

fn active_edits(c: Connection, edits: const lsp::TextEdit[:]) -> bool {
    var changes: diff::Change[>..] = [];
    var updated: u8[>..] = [];
    lsp::generate_transaction_from_edits(current_document(c), edits, changes, updated);
    if changed_size(buffer.length, changes) > unix::document_limit() { return false; }
    for change in changes { edit(change.start, change.end, updated[change.a..change.b]); }
    true
}

// A formatter's answer belongs to the revision that requested it. The
// caller has already discarded responses to any other revision.
fn document_edits(c: Connection, uri: const u8[:], items: json::WireNode?) -> bool {
    var file: u8[>..] = [];
    var edits: lsp::TextEdit[>..] = [];
    if busy() || !lsp::text_edits(items) || !lsp::decode_uri(uri, file) || !lsp::read_edits(items, edits) { return false; }
    if file == buffer.path { active_edits(c, edits) }
    else { hidden_edits(file, c.client.encoding, edits) }
}

// Hand a valid edit to the editor. It applies one change at a time and
// asks interested servers before each file operation, as the fork does.
fn workspace_edit(c: Connection, edit: json::WireNode?) -> bool {
    if busy() || !lsp::workspace_edit(edit) { return false; }
    rpc::value(result.workspace, edit);
    result.edit_provider = c.client.id;
    event::request_redraw(redraw);
    true
}

fn take_workspace_edit(out: u8[>..]&) -> i64 {
    out.append(result.workspace);
    result.workspace.clear();
    edit_failure.reason.clear();
    edit_failure.change = -1;
    result.edit_provider
}

fn edit_failed(change: i64, error: const u8[:]) {
    edit_failure.change = change;
    edit_failure.reason.append(error);
}

fn provider_encoding(id: i64) -> lsp::OffsetEncoding {
    for c in connections { if c.client.id == id { return c.client.encoding; } }
    lsp::OffsetEncoding.Utf16
}

fn document_version(file: const u8[:]) -> i64 {
    let index = document_index(file);
    if index < 0 { -1 } else { documents[index].number }
}
