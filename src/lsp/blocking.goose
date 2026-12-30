// Some Helix actions must finish before the next editor key or filesystem
// operation. A bounded wait services notifications and configuration, while
// unrelated interactive responses return to the asynchronous receive queue.
namespace svc;

import platform.linux;
import lsp.requests;
namespace req = lsp_request;

fn blocking_frame(c: Connection, seq: i64, bytes: const u8[:], postponed: u8[>..]&,
                  out: u8[>..]&) -> bool {
    var nodes: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(bytes, nodes, decoded);
    if err.len > 0 { return false; }
    let kind = rpc::classify(root);
    let method = rpc::string(root, "method");
    if kind == rpc::Kind.Success || kind == rpc::Kind.Failure {
        if rpc::integer(root, "id", -1) == seq {
            let _ = rpc::take_request(c.wire, seq);
            if kind == rpc::Kind.Success { rpc::value(out, json::member(root, "result")); }
            return true;
        }
    } else if kind == rpc::Kind.Notification {
        language_notification(c, method, json::member(root, "params"));
        return false;
    } else if kind == rpc::Kind.Request && method != req::ShowMessageRequest && method != req::ShowDocument {
        let id .= json::member(root, "id");
        if method == req::ApplyWorkspaceEdit {
            let _ = rpc::reply(c.wire, id, "{\"applied\":false,\"failureReason\":\"Editor transaction in progress\"}");
        } else { language_request(c, id, method, json::member(root, "params")); }
        return false;
    }
    if bytes.len + 32 > unix::document_limit() - postponed.len {
        c.wire.failed = true;
        return false;
    }
    rpc::frame(postponed, bytes);
    false
}

fn wait_response(c: Connection, seq: i64, deadline: i64, response: u8[>..]&) -> bool {
    if seq <= 0 { return false; }
    var postponed: u8[>..] = [];
    defer { rpc::restore_input(c.wire, postponed); }
    var bytes: u8[>..] = [];
    let expires = min(deadline, rpc::now() + c.wire.timeout_ms);
    while rpc::now() < expires && !c.wire.failed && !c.wire.eof {
        let _ = rpc::flush(c.wire);
        if !rpc::receive(c.wire, bytes) { sleep_ms(1); continue; }
        if blocking_frame(c, seq, bytes, postponed, response) { return response.len > 0; }
    }
    let _ = rpc::cancel(c.wire, seq);
    false
}
