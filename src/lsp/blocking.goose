// Some Helix actions must finish before the next editor key or filesystem
// operation. A bounded wait services notifications and configuration, while
// unrelated interactive responses return to the asynchronous receive queue.
namespace svc;

import platform.linux;
import lsp.requests;

fn blocking_frame(c: Connection, seq: i64, bytes: const u8[:], postponed: u8[>..]&,
                  out: u8[>..]&) -> bool {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, nodes, decoded);
    if err.len > 0 { return false; }
    let kind = rpc::classify(root);
    let name = rpc::string(root, "method");
    if kind == rpc::Kind.Success || kind == rpc::Kind.Failure {
        if rpc::integer(root, "id", -1) == seq {
            let _ = rpc::take_request(c.wire, seq);
            if kind == rpc::Kind.Success { rpc::value(out, json::member(root, "result")); }
            return true;
        }
    } else if kind == rpc::Kind.Notification {
        language_notification(c, name, json::member(root, "params"));
        return false;
    } else if kind == rpc::Kind.Request && !waits_for_editor(name) {
        language_request(c, json::member(root, "id"), name, json::member(root, "params"));
        return false;
    }
    if bytes.len + 32 > unix::document_limit() - postponed.len {
        c.wire.failed = true;
        return false;
    }
    rpc::frame(postponed, bytes);
    false
}

// The answer to these comes after the editor or the user has done something.
fn waits_for_editor(name: const u8[:]) -> bool {
    let method, _ = named(lsp::METHODS, name);
    method == lsp::Method.ShowMessage || method == lsp::Method.ShowDocument || method == lsp::Method.ApplyWorkspaceEdit
}

fn wait_response(c: Connection, seq: i64, deadline: i64, response: u8[>..]&) -> bool {
    if seq <= 0 { return false; }
    var postponed: u8[>..] = [];
    defer { rpc::restore_input(c.wire, postponed); }
    var bytes: u8[>..] = [];
    while rpc::now() < deadline && !c.wire.failed && !c.wire.eof && !c.wire.gone {
        let _ = rpc::flush(c.wire);
        if !rpc::receive(c.wire, bytes) { sleep_ms(1); continue; }
        if blocking_frame(c, seq, bytes, postponed, response) { return response.len > 0; }
    }
    let _ = rpc::cancel(c.wire, seq);
    false
}
