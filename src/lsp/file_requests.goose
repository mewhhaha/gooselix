// helix-view/src/editor.rs move_path_with_overwrite, create_path and
// delete_path. Interested servers can return a workspace edit to apply
// before the operation touches the disk.
namespace svc;

import lsp.blocking;


enum FileOperation { Create, Rename, Delete }

fn operation_request(op: FileOperation) -> const u8[:], lsp::Method {
    match op {
        Create => { return "willCreate", lsp::Method.WillCreateFiles; },
        Rename => { return "willRename", lsp::Method.WillRenameFiles; },
        Delete => { return "willDelete", lsp::Method.WillDeleteFiles; },
    }
}

fn interested(c: Connection, op: FileOperation, target: const u8[:], origin: const u8[:], directory: bool,
              params: u8[>..]&) -> bool {
    if !c.client.initialized || c.wire.handle <= 0 { return false; }
    let key, _ = operation_request(op);
    let matched = if op == FileOperation.Rename { origin } else { target };
    lsp::operation_params(svc_pool::bytes(c.client.capabilities), key, target, origin, matched, directory, params)
}

// Nested edits can open documents and reorder the connections. Visit the
// servers that were running when the operation began, oldest first.
fn interested_servers(op: FileOperation, target: const u8[:], origin: const u8[:], directory: bool, out: i64[>..]&) {
    if !file_permitted(target) || (origin.len > 0 && !file_permitted(origin)) { return; }
    let first = out.len;
    var params: u8[>..] = [];
    for c in connections {
        params.clear();
        if interested(c, op, target, origin, directory, params) { out.push(c.client.id); }
    }
    sort(out[first..]) { a, b => a < b };
}

fn flush_changes() { for c in connections { send_changes(c); } }

// Return the server's edit, or nothing when it fails or takes more than
// five seconds. Its answer never blocks the operation.
fn will_operation(id: i64, op: FileOperation, target: const u8[:], origin: const u8[:], directory: bool,
                  edit: u8[>..]&) {
    let _, method = operation_request(op);
    for c in connections {
        var params: u8[>..] = [];
        if c.client.id != id || !interested(c, op, target, origin, directory, params) { continue; }
        let seq = rpc::request(c.wire, method, params);
        var response: u8[>..] = [];
        if !wait_response(c, seq, rpc::now() + 5000, response) { return; }
        var nodes: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let value, err = json::parse(response, nodes, decoded);
        if err.len == 0 && lsp::workspace_edit(value) { edit.append(response); }
        return;
    }
}
