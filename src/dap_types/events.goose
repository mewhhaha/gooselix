// helix-dap-types/src/lib.rs. Decode event bodies before applying a
// partial state change. Serde accepts records as maps or field sequences.
namespace dap_types;

import lsp.jsonrpc;

fn layout(body: json::WireNode?, count: i64) -> bool {
    if rpc::object(body) { return true; }
    rpc::array(body) && rpc::nth(body,count-1) != null && rpc::nth(body,count) == null
}

fn field(body: json::WireNode?, name: const u8[:], pos: i64) -> json::WireNode? {
    if rpc::array(body) { return rpc::nth(body,pos); }
    json::member(body,name)
}

fn string_field(n: json::WireNode?, required: bool = false) -> bool {
    let _,ok = json::as_string(n);
    ok || (!required && !rpc::nonnull(n))
}

fn unsigned_field(n: json::WireNode?) -> bool {
    let _,ok = json::as_u64(n);
    ok || !rpc::nonnull(n)
}

fn bool_field(n: json::WireNode?) -> bool {
    let _,ok = json::as_bool(n);
    ok || !rpc::nonnull(n)
}

fn stopped_body(body: json::WireNode?) -> bool {
    if !layout(body,7) || !string_field(field(body,"reason",0),true) ||
       !string_field(field(body,"description",1)) || !bool_field(field(body,"preserveFocusHint",3)) ||
       !string_field(field(body,"text",4)) || !bool_field(field(body,"allThreadsStopped",5)) {
        return false;
    }
    let thread .= field(body,"threadId",2);
    let _,valid = json::as_i64(thread);
    if !valid && rpc::nonnull(thread) { return false; }
    let ids .= field(body,"hitBreakpointIds",6);
    if !rpc::nonnull(ids) { return true; }
    if !rpc::array(ids) { return false; }
    var id .= rpc::first(ids);
    while id {
        let n,number = json::as_i64(id);
        if !number || n < -2147483648 || n > 2147483647 { return false; }
        id .= id.next;
    }
    true
}

recursive fn source(n: json::WireNode?) -> bool {
    if !layout(n,8) || !string_field(field(n,"name",0)) || !string_field(field(n,"path",1)) ||
       !unsigned_field(field(n,"sourceReference",2)) || !string_field(field(n,"presentationHint",3)) ||
       !string_field(field(n,"origin",4)) { return false; }
    let sources .= field(n,"sources",5);
    if rpc::nonnull(sources) {
        if !rpc::array(sources) { return false; }
        var child .= rpc::first(sources);
        while child {
            if !source(child) { return false; }
            child .= child.next;
        }
    }
    let sums .= field(n,"checksums",7);
    if !rpc::nonnull(sums) { return true; }
    if !rpc::array(sums) { return false; }
    var item .= rpc::first(sums);
    while item {
        if !layout(item,2) || !string_field(field(item,"algorithm",0),true) ||
           !string_field(field(item,"checksum",1),true) { return false; }
        item .= item.next;
    }
    true
}

fn output_body(body: json::WireNode?) -> bool {
    if !layout(body,8) || !string_field(field(body,"output",0),true) || !string_field(field(body,"category",1)) ||
       !string_field(field(body,"group",2)) || !unsigned_field(field(body,"line",3)) ||
       !unsigned_field(field(body,"column",4)) || !unsigned_field(field(body,"variablesReference",5)) { return false; }
    let src .= field(body,"source",6);
    !rpc::nonnull(src) || source(src)
}
