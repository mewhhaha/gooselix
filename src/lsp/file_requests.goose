// helix-view/src/editor.rs move_path_with_overwrite, create_path and
// delete_path. Ask interested language servers for accompanying text edits
// before touching disk. Each server can fail without blocking the operation.
namespace svc;

import lsp.blocking;

namespace req = lsp_request;

fn merge_before_operation(c: Connection, changes: json::WireNode?) {
    if !rpc::object(changes) { return; }
    var edits: Edit[>..] = [];
    var files: FileEdit[>..] = [];
    edits.append(result.edits);
    files.append(result.files);
    let at = result.paths.len;
    let base = result.original.len;
    var active: u8[>..] = [];
    var updated: u8[>..] = [];
    active.append(result.data);
    updated.append(result.updated);
    if merge_workspace_edit(c, changes, true) { return; }
    // Preserve the main workspace edit when the server returned an invalid
    // change or a resource operation that would recursively invoke itself.
    result.edits.clear();
    result.edits.append(edits);
    result.files.clear();
    result.files.append(files);
    result.paths.resize(at, 0);
    result.original.resize(base, 0);
    result.data.clear();
    result.data.append(active);
    result.updated.clear();
    result.updated.append(updated);
}

fn request_operation(c: Connection, method: const u8[:], params: const u8[:], deadline: i64) {
    var name: u8[>..] = [];
    var data: u8[>..] = [];
    name.append(method);
    data.append(params);
    send_changes(c);
    let seq = rpc::request(c.wire, name, data);
    var response: u8[>..] = [];
    if !wait_response(c, seq, deadline, response) { return; }
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let value, err = json::parse(response, nodes, decoded);
    if err.len == 0 { merge_before_operation(c, value); }
}

fn before_operation(key: const u8[:], method: const u8[:], destination: const u8[:], source: const u8[:],
                    directory: bool, deadline: i64) {
    if !file_permitted(destination) || !file_permitted(source) { return; }
    // A response can append paths and replace earlier proposals.
    var name: u8[>..] = [];
    var option: u8[>..] = [];
    name.append(method);
    option.append(key);
    var target: u8[>..] = [];
    var origin: u8[>..] = [];
    target.append(destination);
    origin.append(source);
    for c in connections {
        if !c.client.initialized || c.wire.handle <= 0 || rpc::now() >= deadline { continue; }
        var params: u8[>..] = [];
        if lsp::operation_params(svc_pool::bytes(c.client.capabilities), option, target, origin, directory, params) {
            request_operation(c, name, params, deadline);
        }
    }
}

fn will_move(origin: const u8[:], target: const u8[:], directory: bool = false) {
    if !lsp_enabled || busy() || origin == target { return; }
    before_operation("willRename", req::WillRenameFiles, target, origin, directory, rpc::now() + 5000);
}

fn will_resources() {
    if !lsp_enabled || (result.creates.len == 0 && result.renames.len == 0 && result.deletes.len == 0) { return; }
    let deadline = rpc::now() + 5000;
    for step, i in result.operations {
        preparing_resource = i;
        if step.kind == Operation.Create {
            let r = result.creates[step.index];
            if !r.directory {
                before_operation("willCreate", req::WillCreateFiles, result.paths[r.path_a..r.path_b], "", false, deadline);
            }
        } else if step.kind == Operation.Rename {
            let r = result.renames[step.index];
            before_operation("willRename", req::WillRenameFiles, result.paths[r.new_a..r.new_b],
                             result.paths[r.old_a..r.old_b], r.directory, deadline);
        } else {
            let r = result.deletes[step.index];
            before_operation("willDelete", req::WillDeleteFiles, result.paths[r.path_a..r.path_b], "", r.directory, deadline);
        }
    }
    preparing_resource = -1;
}
