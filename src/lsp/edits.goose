// Workspace text edits become unsaved editor transactions. File creation,
// renaming and deletion are never inferred from a missing textDocument.
namespace svc;

import lsp.connections;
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
    if !path::regular(metadata) || !disk::read(file, metadata, out) { return false; }
    var encoding_name: u8[>..] = [];
    var bom = false;
    return encoding::decode_in_place(out, "", encoding_name, bom);
}

// Files are mutated by the editor only after all operations are validated.
// Later text edits use the new URI but still target the old document until
// the rename has been applied.
fn file_name(uri: const u8[:], out: u8[>..]&, allow_directory: bool = false) -> bool {
    var raw: u8[>..] = [];
    if !lsp::decode_uri(uri, raw) || !starts_with(raw, "/") ||
       (!allow_directory && ends_with(raw, "/")) { return false; }
    path::canonicalize(raw, out) && out != "/"
}

fn original_path(file: u8[>..]&) -> bool {
    for n in result.renames.len {
        let r = result.renames[result.renames.len - 1 - n];
        let source = result.paths[r.old_a..r.old_b];
        let target = result.paths[r.new_a..r.new_b];
        if path::in_tree(file,source,r.directory) { return false; }
        if path::in_tree(file,target,r.directory) {
            var name: u8[>..] = [];
            name.append(source);
            name.append(file[target.len..]);
            if name.len >= 4096 { return false; }
            file.clear();
            file.append(name);
        }
    }
    true
}

fn file_edit(file: const u8[:]) -> i64 {
    for e, i in result.files {
        if result.paths[e.path_a..e.path_b] == file { return i; }
    }
    -1
}

fn staged(entries: const ResourceFile[:], file: const u8[:]) -> bool {
    for entry in entries {
        if path::in_tree(file,result.paths[entry.path_a..entry.path_b],entry.directory) { return true; }
    }
    false
}

fn resource_used(file: const u8[:], directory: bool = false) -> bool {
    for entry in result.creates {
        if path::in_tree(result.paths[entry.path_a..entry.path_b],file,directory) { return true; }
    }
    for entry in result.deletes {
        let deleted = result.paths[entry.path_a..entry.path_b];
        if path::in_tree(deleted,file,directory) || path::in_tree(file,deleted,entry.directory) { return true; }
    }
    for r in result.renames {
        let old = result.paths[r.old_a..r.old_b];
        let dest = result.paths[r.new_a..r.new_b];
        if path::in_tree(old,file,directory) || path::in_tree(dest,file,directory) ||
           path::in_tree(file,old,r.directory) || path::in_tree(file,dest,r.directory) { return true; }
    }
    false
}

// helix-view/src/handlers/lsp.rs apply_document_resource_op. Keep editor
// buffers on deletion. Explicit overwrite takes precedence over ignoreIfExists.
fn stage_resource(record: json::Node?, create: bool) -> bool {
    var file: u8[>..] = [];
    if !file_name(rpc::string(record, "uri"), file, !create) { return false; }
    let options .= json::member(record, "options");
    let target = path::metadata(file, false);
    let overwrite = create && rpc::boolean(options, "overwrite");
    let recurse = !create && rpc::boolean(options, "recursive");
    let kind = target.mode & 0xf000;
    let directory = !create && (kind == 0x4000 || (kind == 0xa000 && path::directory(file)));
    if resource_used(file,directory) { return false; }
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
        let ignore = rpc::boolean(options, "ignoreIfNotExists");
        if !target.exists { return ignore; }
        if ignore && kind == 0xa000 && !path::metadata(file).exists { return true; }
        if directory && !recurse && !disk::empty_directory(file,target) { return false; }
    }
    if file.len > unix::document_limit() - result.paths.len { return false; }
    let a = result.paths.len;
    result.paths.append(file);
    let change = ResourceFile { a, result.paths.len, overwrite, directory, recurse, target };
    if create { result.creates.push(change); }
    else { result.deletes.push(change); }
    event::request_redraw(redraw);
    true
}

fn stage_rename(record: json::Node?) -> bool {
    var old: u8[>..] = [];
    var dest: u8[>..] = [];
    if !file_name(rpc::string(record, "oldUri"), old, true) ||
       !file_name(rpc::string(record, "newUri"), dest, true) { return false; }
    if old == dest { return true; }
    let options .= json::member(record, "options");
    let overwrite = rpc::boolean(options, "overwrite");
    let source = path::metadata(old,false);
    let target = path::metadata(dest,false);
    if target.exists && !overwrite { return rpc::boolean(options, "ignoreIfExists"); }
    let kind = source.mode & 0xf000;
    let directory = kind == 0x4000 || (kind == 0xa000 && path::directory(old));
    if source.exists && !path::regular(source) && !directory && kind != 0xa000 { return false; }
    if !source.exists && document_index(old) < 0 { return false; }
    if !is_dir(path::parent(dest)) || resource_used(old,directory) || resource_used(dest,directory) {
        return false;
    }
    if directory && (path::in_tree(dest,old) || path::in_tree(old,dest)) { return false; }
    if target.exists {
        if !source.exists || (kind == 0x4000) != ((target.mode & 0xf000) == 0x4000) { return false; }
        if kind == 0x4000 {
            if !disk::empty_directory(dest,target) { return false; }
        } else if !path::regular(target) && (target.mode & 0xf000) != 0xa000 { return false; }
    }
    // Never shadow a destination buffer, including a new, unsaved file
    // under an otherwise empty directory.
    if path::in_tree(buffer.path,dest,directory) { return false; }
    for doc in documents {
        if path::in_tree(stored(doc.file),dest,directory) { return false; }
    }
    for file in result.files {
        if path::in_tree(result.paths[file.path_a..file.path_b],dest,directory) { return false; }
    }
    if old.len + dest.len > unix::document_limit() - result.paths.len { return false; }
    let a = result.paths.len;
    result.paths.append(old);
    let b = result.paths.len;
    result.paths.append(dest);
    result.renames.push(RenameFile { a, b, b, result.paths.len, overwrite, directory, source, target });
    event::request_redraw(redraw);
    true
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

fn external_edits(file: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:]) -> bool {
    let previous = file_edit(file);
    var original: u8[>..] = [];
    var updated: u8[>..] = [];
    if previous >= 0 {
        let e = result.files[previous];
        let base = result.updated[e.new_a..e.new_b];
        if !apply_to_text(base, encoding, edits, updated) { return false; }
        return stage_revision(previous, updated);
    }
    if !staged(result.creates, file) && !read_target(file, original) { return false; }
    if !apply_to_text(original, encoding, edits, updated) { return false; }
    if original == updated { return true; }
    let limit = unix::document_limit();
    if file.len > limit - result.paths.len || original.len > limit - result.original.len ||
       updated.len > limit - result.updated.len || result.files.len >= limit / 48 { return false; }
    let path_a = result.paths.len;
    let old_a = result.original.len;
    let new_a = result.updated.len;
    result.paths.append(file);
    result.original.append(original);
    result.updated.append(updated);
    result.files.push(FileEdit { path_a, result.paths.len, old_a, result.original.len, new_a, result.updated.len });
    event::request_redraw(redraw);
    true
}

fn stage_active(changes: const diff::Change[:], text: const u8[:]) -> bool {
    if changed_size(buffer.text.len, changes) > unix::document_limit() { return false; }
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
        original.append(buffer.text[last..change.start]);
        original.append(result.data[change.a..change.b]);
        last = change.end;
    }
    original.append(buffer.text[last..]);
    if !apply_to_text(original, c.client.encoding, edits, updated) { return false; }
    diff::compare_ropes(buffer.text, updated, changes);
    stage_active(changes, updated)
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
            if path::in_tree(file,result.paths[r.new_a..r.new_b],r.directory) { return false; }
        }
    } else if !original_path(file) || staged(result.deletes, file) { return false; }
    var edits: lsp::TextEdit[>..] = [];
    if !lsp::read_edits(items, edits) { return false; }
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
    result.paths.clear();
    result.original.clear();
    result.updated.clear();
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
