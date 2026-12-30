// Workspace text edits become unsaved editor transactions. File creation,
// renaming and deletion are never inferred from a missing textDocument.
namespace svc;

import lsp.connections;
import lsp.text_edits;
import lsp.resources;
import lsp_types.completion;
import view.encoding;
import stdx.fs;
import stdx.remove;
import platform.linux;

// Wait for the editor to verify every original document and apply the
// changes before acknowledging an inbound workspace/applyEdit. If a
// code action also supplied a command, submit it only after the resulting
// didChange/didOpen notifications have reached the connection's queue.
var prepared_command: u8[>..] = [];
var prepared_provider: i64 = 0;

fn edits_applied(ok: bool) {
    if result.workspace_provider > 0 {
        var parsed: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let id, _ = json::parse(result.workspace_id, parsed, decoded);
        for c in connections {
            if c.client.id != result.workspace_provider || c.wire.handle <= 0 { continue; }
            let answer = if ok { "{\"applied\":true}" }
                else { "{\"applied\":false,\"failureReason\":\"Editor could not apply workspace edit\"}" };
            let _ = rpc::reply(c.wire, id, answer);
            break;
        }
        result.workspace_provider = 0;
        result.workspace_id.clear();
    }
    if ok && result.command_provider > 0 {
        prepared_command.clear();
        prepared_command.append(result.after_command);
        prepared_provider = result.command_provider;
    }
    result.command_provider = 0;
    result.after_command.clear();
}

fn send_prepared_command() {
    if prepared_provider == 0 { return; }
    for c in connections {
        if c.client.id != prepared_provider || c.wire.handle <= 0 { continue; }
        send_changes(c);
        let _ = rpc::request(c.wire, lsp_request::ExecuteCommand, prepared_command);
        break;
    }
    prepared_provider = 0;
    prepared_command.clear();
}

fn read_target(file: const u8[:], out: u8[>..]&) -> bool {
    if cached_text(file, out) { return true; }
    let metadata = path::metadata(file);
    if !path::regular(metadata) || !disk::read(file, metadata, out) { return false; }
    var encoding_name: u8[>..] = [];
    var bom = false;
    return encoding::decode_in_place(out, "", encoding_name, bom);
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

// Later TextDocumentEdits address the preceding group's result. Keep
// only the first base and the latest revision, regardless of how often
// a provider revisits a file. The two sets have separate stack budgets.
fn stage_revision(index: i64, text: const u8[:]) -> bool {
    let file = result.files[index];
    let end = result.updated.len;
    let delta = text.len - (file.new_b - file.new_a);
    if delta > unix::document_limit() - end { return false; }
    if delta != 0 {
        if delta > 0 { result.updated.resize(end + delta, 0); }
        if file.new_b < end {
            result.updated[file.new_b + delta..end + delta].move_from(result.updated[file.new_b..end]);
        }
        if delta < 0 { result.updated.pop_n(-delta); }
        result.files[index].new_b += delta;
        for i in index + 1..result.files.len {
            result.files[i].new_a += delta;
            result.files[i].new_b += delta;
        }
    }
    result.updated[file.new_a..file.new_a + text.len].move_from(text);
    true
}

fn external_edits(file: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:],
                  creation: i64 = -1) -> bool {
    let previous = file_edit(file,creation);
    var original: u8[>..] = [];
    var updated: u8[>..] = [];
    if previous >= 0 {
        let e = result.files[previous];
        let base = result.updated[e.new_a..e.new_b];
        if !apply_to_text(base, encoding, edits, updated) { return false; }
        return stage_revision(previous, updated);
    }
    if creation < 0 && !read_target(file, original) { return false; }
    if !apply_to_text(original, encoding, edits, updated) { return false; }
    if original == updated { return true; }
    let limit = unix::document_limit();
    if file.len > limit - result.paths.len || original.len > limit - result.original.len ||
       updated.len > limit - result.updated.len || result.files.len >= limit / 56 { return false; }
    let path_a = result.paths.len;
    let old_a = result.original.len;
    let new_a = result.updated.len;
    result.paths.append(file);
    result.original.append(original);
    result.updated.append(updated);
    result.files.push(FileEdit { path_a, result.paths.len, old_a, result.original.len, new_a, result.updated.len, creation });
    event::request_redraw(redraw);
    true
}

fn stage_active(changes: const diff::Change[:], text: const u8[:]) -> bool {
    if changed_size(snapshot_text().len, changes) > unix::document_limit() { return false; }
    result.edits.clear();
    result.data.clear();
    for change in changes { edit(change.start, change.end, text[change.a..change.b]); }
    true
}

fn active_edits(c: Connection, edits: const lsp::TextEdit[:]) -> bool {
    var changes: diff::Change[>..] = [];
    var updated: u8[>..] = [];
    if result.edits.len == 0 {
        lsp::generate_transaction_from_edits(current_document(c), edits, changes, updated);
        return stage_active(changes, updated);
    }
    var original: u8[>..] = [];
    var last = 0;
    for change in result.edits {
        original.append(snapshot_text()[last..change.start]);
        original.append(result.data[change.a..change.b]);
        last = change.end;
    }
    original.append(snapshot_text()[last..]);
    if !apply_to_text(original, c.client.encoding, edits, updated) { return false; }
    diff::compare_ropes(snapshot_text(), updated, changes);
    stage_active(changes, updated)
}

fn document_edits(c: Connection, uri: const u8[:], version: i64, items: json::WireNode?,
                  before_operation: bool = false) -> bool {
    var name: u8[>..] = [];
    if !rpc::array(items) || !file_name(uri, name) { return false; }
    var file: u8[>..] = [];
    let prior = if before_operation { max(0,preparing_resource) } else { result.operations.len };
    let origin = resource_at(name,prior,file);
    if origin.removed || (origin.meta.mode & 0xf000) == 0x4000 { return false; }
    var edits: lsp::TextEdit[>..] = [];
    if !lsp::read_edits(items, edits) { return false; }
    if origin.creation >= 0 {
        if version >= 0 { return false; }
        return external_edits(file,c.client.encoding,edits,origin.creation);
    }
    if file == buffer.path {
        if version >= 0 && version != buffer.version { return false; }
        return active_edits(c, edits);
    }
    if version >= 0 {
        let index = document_index(file);
        if index < 0 || documents[index].version != version || !associated(documents[index], c.client.id) {
            return false;
        }
    }
    return external_edits(file, c.client.encoding, edits);
}

var failed_change: i64 = -1;

fn workspace_edit(c: Connection, changes: json::WireNode?) -> bool {
    failed_change = -1;
    if !rpc::object(changes) || busy() { return false; }
    if merge_workspace_edit(c, changes, false) { return true; }
    // Never hand the editor half an operation if a later document failed.
    result.edits.clear();
    result.files.clear();
    result.operations.clear();
    result.renames.clear();
    result.creates.clear();
    result.deletes.clear();
    result.paths.clear();
    result.original.clear();
    result.updated.clear();
    result.data.clear();
    false
}

fn merge_workspace_edit(c: Connection, changes: json::WireNode?, before_operation: bool) -> bool {
    let documents .= json::member(changes, "documentChanges");
    let files .= json::member(changes, "changes");
    var ok = true;
    var index = 0;
    if rpc::array(documents) {
        var record .= rpc::first(documents);
        while record {
            let target .= json::member(record, "textDocument");
            let kind = rpc::string(record, "kind");
            if before_operation && kind.len > 0 { ok = false; }
            else if kind == "rename" { ok = stage_rename(record); }
            else if kind == "create" || kind == "delete" { ok = stage_resource(record, kind == "create"); }
            else if kind.len == 0 {
                ok = document_edits(c, rpc::string(target, "uri"), rpc::integer(target, "version", -1),
                                    json::member(record, "edits"), before_operation);
            } else { ok = false; }
            if !ok { break; }
            index++;
            record .= record.next;
        }
    } else if rpc::object(files) {
        var file .= rpc::first(files);
        while file {
            if !document_edits(c, file.key, -1, file, before_operation) { ok = false; break; }
            index++;
            file .= file.next;
        }
    } else { return !rpc::nonnull(documents) && !rpc::nonnull(files); }
    if !ok && !before_operation { failed_change = index; }
    return ok;
}
