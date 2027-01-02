// helix-dap/src/transport.rs. DAP uses the shared wire framing, with
// request_seq for matching replies and seq for reverse requests.
namespace dap;

import lsp.transport;
import dap_types.errors;

let STREAM_CLOSED: const u8[:] = "server closed the stream";
let CHANNEL_CLOSED: const u8[:] = "channel closed";

// serde decodes the envelope of every frame, and a mismatch ends the
// transport like the end of the stream.
enum Payload { Event, Request, Response, Invalid }

fn payload(root: json::WireNode?) -> Payload {
    let kind = rpc::string(root, "type");
    if kind == "event" && rpc::string_field(json::member(root, "event"), true) { return Payload.Event; }
    if kind == "request" && numbered(root, "seq") { return Payload.Request; }
    if kind == "response" && numbered(root, "request_seq") && answered(root) { return Payload.Response; }
    Payload.Invalid
}

fn numbered(root: json::WireNode?, key: const u8[:]) -> bool {
    let _, number = json::as_u64(json::member(root, key));
    number && rpc::string_field(json::member(root, "command"), true)
}

fn answered(root: json::WireNode?) -> bool {
    let _, known = json::as_bool(json::member(root, "success"));
    known && rpc::string_field(json::member(root, "message"))
}

// The fork shows the Debug form of the body, not the message beside it.
fn failure_text(body: json::WireNode?, out: u8[>..]&) {
    if !rpc::nonnull(body) { out.append("None"); return; }
    out.append("Some(");
    dap_wire::debug_value(out, body);
    out.push(')');
}

fn request(t: rpc::Transport&, command: dap_types::Command, arguments: const u8[:],
           meta: rpc::Request = rpc::Request {}) -> i64 {
    t.seq++;
    var body: u8[>..] = [];
    format(body, "{\"seq\":", t.seq, ",\"type\":\"request\",\"command\":");
    json::format_string(body, dap_types::wire_name(command));
    if arguments.len > 0 { format(body, ",\"arguments\":", arguments); }
    body.push('}');
    var r = meta;
    r.command = command;
    if !rpc::register(t, body, r) { return -1; }
    t.seq
}

fn reply(t: rpc::Transport&, incoming: json::WireNode?, success: bool, result: const u8[:]) -> bool {
    reply_to(t, rpc::integer(incoming, "seq"), rpc::string(incoming, "command"), success, result)
}

fn reply_to(t: rpc::Transport&, seq: i64, command: const u8[:], success: bool, result: const u8[:]) -> bool {
    t.seq++;
    var body: u8[>..] = [];
    format(body, "{\"type\":\"response\",\"seq\":", t.seq,
           ",\"request_seq\":", seq, ",\"command\":");
    json::format_string(body, command);
    body.append(",\"success\":");
    json::format_bool(body, success);
    body.append(",\"message\":");
    if success { format(body, "null,\"body\":", if result.len > 0 { result } else { "null" }); }
    else {
        json::format_string(body, result);
        body.append(",\"body\":null");
    }
    body.push('}');
    rpc::enqueue(t, body)
}
