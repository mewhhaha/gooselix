// Workspace text edits become unsaved editor transactions. File creation,
// renaming and deletion are never inferred from a missing textDocument.
namespace svc;

import lsp.connections;
import lsp_types.completion;
import view.encoding;

// Wait for the editor to verify every original document and apply the
// changes before acknowledging an inbound workspace/applyEdit. If a
// code action also supplied a command, submit it only after the resulting
// didChange/didOpen notifications have reached the connection's queue.
var prepared_command: u8[>..] = [];
var prepared_provider: i64 = 0;

fn edits_applied(ok: bool) {
    if result.workspace_provider > 0 {
        var parsed: json::Node[>..] = [];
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
    if !path::regular(metadata) || metadata.size > 32 * 1024 * 1024 { return false; }
    var data: u8[>..] = [];
    var encoding_name: u8[>..] = [];
    var bom = false;
    return read_file(file, data) && encoding::decode(data, "", out, encoding_name, bom);
}

// Files are mutated by the editor only after all operations are validated.
// Later text edits use the new URI but still target the old document until
// the rename has been applied.
fn file_name(uri: const u8[:], out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !lsp::decode_uri(uri, raw) || !starts_with(raw, "/") || ends_with(raw, "/") { return false; }
    path::canonicalize(raw, out) && out != "/"
}

fn original_path(file: u8[>..]&) -> bool {
    for n in result.renames.len {
        let r = result.renames[result.renames.len - 1 - n];
        if file == result.data[r.old_a..r.old_b] { return false; }
        if file == result.data[r.new_a..r.new_b] {
            file.clear();
            file.append(result.data[r.old_a..r.old_b]);
        }
    }
    true
}

fn file_edit(file: const u8[:]) -> i64 {
    for e, i in result.files {
        if result.data[e.path_a..e.path_b] == file { return i; }
    }
    -1
}

fn staged(entries: const ResourceFile[:], file: const u8[:]) -> bool {
    for entry in entries {
        if result.data[entry.path_a..entry.path_b] == file { return true; }
    }
    false
}

fn resource_used(file: const u8[:]) -> bool {
    if staged(result.creates, file) || staged(result.deletes, file) { return true; }
    for r in result.renames {
        if file == result.data[r.old_a..r.old_b] || file == result.data[r.new_a..r.new_b] { return true; }
    }
    false
}

// helix-view/src/handlers/lsp.rs apply_document_resource_op. Limit client
// resource operations to ordinary files and keep editor buffers available
// on deletion. Explicit overwrite takes precedence over ignoreIfExists.
fn stage_resource(record: json::Node?, create: bool) -> bool {
    var file: u8[>..] = [];
    if !file_name(rpc::string(record, "uri"), file) || resource_used(file) { return false; }
    let options .= json::member(record, "options");
    let target = path::metadata(file, false);
    let overwrite = create && rpc::boolean(options, "overwrite");
    if create {
        if target.exists && !overwrite { return rpc::boolean(options, "ignoreIfExists"); }
        if file_edit(file) >= 0 || file == buffer.path || document_index(file) >= 0 { return false; }
        if target.exists && !path::regular(target) { return false; }
        var dir = path::parent(file);
        while dir != "/" {
            let parent = path::metadata(dir);
            if parent.exists {
                if !is_dir(dir) { return false; }
                break;
            }
            if resource_used(dir) { return false; }
            dir = path::parent(dir);
        }
    } else {
        if !target.exists { return rpc::boolean(options, "ignoreIfNotExists"); }
        if !path::regular(target) || rpc::boolean(options, "recursive") { return false; }
    }
    let a = result.data.len;
    result.data.append(file);
    let change = ResourceFile { a, result.data.len, overwrite };
    if create { result.creates.push(change); }
    else { result.deletes.push(change); }
    event::request_redraw(redraw);
    true
}

fn stage_rename(record: json::Node?) -> bool {
    var old: u8[>..] = [];
    var dest: u8[>..] = [];
    if !file_name(rpc::string(record, "oldUri"), old) ||
       !file_name(rpc::string(record, "newUri"), dest) { return false; }
    if old == dest { return true; }
    // Disallow overlapping moves and destinations whose contents would be
    // lost from another open buffer or a preceding edit in this operation.
    if resource_used(old) || resource_used(dest) { return false; }
    let source = path::metadata(old, false);
    if !is_dir(path::parent(dest)) || (source.exists && !path::regular(source)) ||
       (!source.exists && document_index(old) < 0) { return false; }
    let options .= json::member(record, "options");
    let overwrite = rpc::boolean(options, "overwrite");
    let target = path::metadata(dest, false);
    if target.exists && !overwrite { return rpc::boolean(options, "ignoreIfExists"); }
    if (target.exists && (!source.exists || !path::regular(target))) || document_index(dest) >= 0 ||
       file_edit(dest) >= 0 || dest == buffer.path { return false; }
    let a = result.data.len;
    result.data.append(old);
    let b = result.data.len;
    result.data.append(dest);
    result.renames.push(RenameFile { a, b, b, result.data.len, overwrite });
    event::request_redraw(redraw);
    true
}

fn apply_to_text(input: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:],
                 out: u8[>..]&) -> bool {
    var starts: i64[>..] = [];
    lsp::index_document(input, starts);
    let doc = lsp::Document { input, starts, encoding };
    var changes: diff::Change[>..] = [];
    var replacement: u8[>..] = [];
    lsp::generate_transaction_from_edits(doc, edits, changes, replacement);
    if changes.len == 0 { return false; }
    var last = 0;
    for h in changes {
        out.append(input[last..h.start]);
        out.append(replacement[h.a..h.b]);
        last = h.end;
    }
    out.append(input[last..]);
    true
}

fn external_edits(file: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:]) -> bool {
    let previous = file_edit(file);
    var original: u8[>..] = [];
    var updated: u8[>..] = [];
    if previous >= 0 {
        let e = result.files[previous];
        original.append(result.data[e.new_a..e.new_b]);
    } else if !staged(result.creates, file) && !read_target(file, original) { return false; }
    if !apply_to_text(original, encoding, edits, updated) { return true; }
    if previous < 0 {
        let a = result.data.len;
        result.data.append(file);
        let b = result.data.len;
        result.data.append(original);
        result.files.push(FileEdit { a, b, b, result.data.len, 0, 0 });
    }
    let index = if previous >= 0 { previous } else { result.files.len - 1 };
    result.files[index].new_a = result.data.len;
    result.data.append(updated);
    result.files[index].new_b = result.data.len;
    event::request_redraw(redraw);
    true
}

fn active_edits(c: Connection, edits: const lsp::TextEdit[:]) {
    if result.edits.len == 0 { apply_edits(current_document(c), edits); return; }
    // Several TextDocumentEdits can refer to the same file. Each group
    // addresses the document resulting from the previous group.
    var original: u8[>..] = [];
    var updated: u8[>..] = [];
    var last = 0;
    for change in result.edits {
        original.append(buffer.text[last..change.start]);
        original.append(result.data[change.a..change.b]);
        last = change.end;
    }
    original.append(buffer.text[last..]);
    if !apply_to_text(original, c.client.encoding, edits, updated) { return; }
    var changes: diff::Change[>..] = [];
    diff::compare_ropes(buffer.text, updated, changes);
    result.edits.clear();
    for change in changes { edit(change.start, change.end, updated[change.a..change.b]); }
}

fn document_edits(c: Connection, uri: const u8[:], version: i64, items: json::Node?,
                  before_operation: bool = false) -> bool {
    var file: u8[>..] = [];
    if !rpc::array(items) || !file_name(uri, file) { return false; }
    if before_operation {
        // A pre-operation request addresses the old paths. It cannot
        // supply text for a destination that does not exist yet.
        if staged(result.creates, file) { return false; }
        for r in result.renames {
            if result.data[r.new_a..r.new_b] == file { return false; }
        }
    } else if !original_path(file) || staged(result.deletes, file) { return false; }
    var edits: lsp::TextEdit[>..] = [];
    if !lsp::read_edits(items, edits) { return false; }
    if file == buffer.path {
        if version >= 0 && version != buffer.version { return false; }
        active_edits(c, edits);
        return true;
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

fn workspace_edit(c: Connection, changes: json::Node?) -> bool {
    failed_change = -1;
    if !rpc::object(changes) || busy() { return false; }
    if merge_workspace_edit(c, changes, false) { return true; }
    // Never hand the editor half an operation if a later document failed.
    result.edits.clear();
    result.files.clear();
    result.renames.clear();
    result.creates.clear();
    result.deletes.clear();
    result.data.clear();
    false
}

fn merge_workspace_edit(c: Connection, changes: json::Node?, before_operation: bool) -> bool {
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
