// helix-dap/src/transport.rs. DAP uses the shared wire framing, with
// request_seq for matching replies and seq for reverse requests.
namespace dap;

import lsp.transport;
import dap_types.lib;

fn request(t: rpc::Transport&, command: const u8[:], arguments: const u8[:],
           meta: rpc::Request = rpc::Request {}) -> i64 {
    t.seq++;
    var body: u8[>..] = [];
    format(body, "{\"seq\":", t.seq, ",\"type\":\"request\",\"command\":");
    json::format_string(body, command);
    if arguments.len > 0 { format(body, ",\"arguments\":", arguments); }
    body.push('}');
    if !rpc::register(t, command, body, meta) { return -1; }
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
    if success {
        if result.len > 0 { format(body, ",\"body\":", result); }
    } else {
        body.append(",\"message\":");
        json::format_string(body, result);
    }
    body.push('}');
    rpc::enqueue(t, body)
}
