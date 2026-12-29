// Workspace text edits become unsaved editor transactions. File creation,
// renaming and deletion are never inferred from a missing textDocument.
namespace svc;

import lsp.connections;
import lsp_types.completion;
import view.encoding;

fn read_target(file: const u8[:], out: u8[>..]&) -> bool {
    if cached_text(file, out) { return true; }
    let metadata = path::metadata(file);
    if !path::regular(metadata) || metadata.size > 32 * 1024 * 1024 { return false; }
    var data: u8[>..] = [];
    var encoding_name: u8[>..] = [];
    var bom = false;
    return read_file(file, data) && encoding::decode(data, "", out, encoding_name, bom);
}

fn external_edits(file: const u8[:], encoding: lsp::OffsetEncoding, edits: const lsp::TextEdit[:]) -> bool {
    var original: u8[>..] = [];
    if !read_target(file, original) { return false; }
    var starts: i64[>..] = [];
    lsp::index_document(original, starts);
    let doc = lsp::Document { original, starts, encoding };
    var changes: diff::Change[>..] = [];
    var replacement: u8[>..] = [];
    lsp::generate_transaction_from_edits(doc, edits, changes, replacement);
    if changes.len == 0 { return true; }
    let a = result.data.len;
    result.data.append(file);
    let b = result.data.len;
    result.data.append(original);
    let c = result.data.len;
    var last = 0;
    for h in changes {
        result.data.append(original[last..h.start]);
        result.data.append(replacement[h.a..h.b]);
        last = h.end;
    }
    result.data.append(original[last..]);
    result.files.push(FileEdit { a, b, b, c, c, result.data.len });
    true
}

fn document_edits(c: Connection, uri: const u8[:], version: i64, items: json::Node?) -> bool {
    var path: u8[>..] = [];
    if !rpc::array(items) || !lsp::decode_uri(uri, path) { return false; }
    var edits: lsp::TextEdit[>..] = [];
    lsp::read_edits(items, edits);
    if path == buffer.path {
        if (version >= 0 && version != buffer.version) || result.edits.len > 0 { return false; }
        apply_edits(current_document(c), edits);
        return true;
    }
    if version >= 0 {
        let index = document_index(path);
        if index < 0 || documents[index].version != version || !associated(documents[index], c.client.id) {
            return false;
        }
    }
    return external_edits(path, c.client.encoding, edits);
}

fn workspace_edit(c: Connection, changes: json::Node?) -> bool {
    if !rpc::object(changes) || busy() { return false; }
    let documents .= json::member(changes, "documentChanges");
    let files .= json::member(changes, "changes");
    var ok = true;
    if rpc::array(documents) {
        var record .= rpc::first(documents);
        while record {
            let target .= json::member(record, "textDocument");
            if !document_edits(c, rpc::string(target, "uri"), rpc::integer(target, "version", -1),
                               json::member(record, "edits")) { ok = false; break; }
            record .= record.next;
        }
    } else if rpc::object(files) {
        var file .= rpc::first(files);
        while file {
            if !document_edits(c, file.key, -1, file) { ok = false; break; }
            file .= file.next;
        }
    } else { return false; }
    if !ok {
        // Never hand the editor half an operation if a later document failed.
        result.edits.clear();
        result.files.clear();
        result.data.clear();
    }
    return ok;
}
