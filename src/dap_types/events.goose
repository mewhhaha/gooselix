// helix-dap-types/src/lib.rs. Decode event bodies before applying a
// partial state change. Serde accepts records as maps or field sequences.
namespace dap_types;

import lsp.jsonrpc;

fn stopped_body(body: json::WireNode?) -> bool {
    if !rpc::layout(body,7) || !rpc::string_field(rpc::field(body,"reason",0),true) ||
       !rpc::string_field(rpc::field(body,"description",1)) || !rpc::bool_field(rpc::field(body,"preserveFocusHint",3)) ||
       !rpc::string_field(rpc::field(body,"text",4)) || !rpc::bool_field(rpc::field(body,"allThreadsStopped",5)) {
        return false;
    }
    let thread .= rpc::field(body,"threadId",2);
    let _,valid = json::as_i64(thread);
    if !valid && rpc::nonnull(thread) { return false; }
    let ids .= rpc::field(body,"hitBreakpointIds",6);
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
    if !rpc::layout(n,8) || !rpc::string_field(rpc::field(n,"name",0)) || !rpc::string_field(rpc::field(n,"path",1)) ||
       !rpc::unsigned_field(rpc::field(n,"sourceReference",2)) || !rpc::string_field(rpc::field(n,"presentationHint",3)) ||
       !rpc::string_field(rpc::field(n,"origin",4)) { return false; }
    let sources .= rpc::field(n,"sources",5);
    if rpc::nonnull(sources) {
        if !rpc::array(sources) { return false; }
        var child .= rpc::first(sources);
        while child {
            if !source(child) { return false; }
            child .= child.next;
        }
    }
    let sums .= rpc::field(n,"checksums",7);
    if !rpc::nonnull(sums) { return true; }
    if !rpc::array(sums) { return false; }
    var item .= rpc::first(sums);
    while item {
        if !rpc::layout(item,2) || !rpc::string_field(rpc::field(item,"algorithm",0),true) ||
           !rpc::string_field(rpc::field(item,"checksum",1),true) { return false; }
        item .= item.next;
    }
    true
}

fn output_body(body: json::WireNode?) -> bool {
    if !rpc::layout(body,8) || !rpc::string_field(rpc::field(body,"output",0),true) || !rpc::string_field(rpc::field(body,"category",1)) ||
       !rpc::string_field(rpc::field(body,"group",2)) || !rpc::unsigned_field(rpc::field(body,"line",3)) ||
       !rpc::unsigned_field(rpc::field(body,"column",4)) || !rpc::unsigned_field(rpc::field(body,"variablesReference",5)) { return false; }
    let src .= rpc::field(body,"source",6);
    !rpc::nonnull(src) || source(src)
}

// Breakpoints accept both map and positional forms. Validate the entire
// reply before applying even the first acknowledgement to editor state.
fn breakpoint(n: json::WireNode?) -> bool {
    if !rpc::layout(n,10) { return false; }
    let _,verified = json::as_bool(rpc::field(n,"verified",1));
    if !verified || !rpc::unsigned_field(rpc::field(n,"id",0)) ||
       !rpc::string_field(rpc::field(n,"message",2)) || !rpc::unsigned_field(rpc::field(n,"line",4)) ||
       !rpc::unsigned_field(rpc::field(n,"column",5)) || !rpc::unsigned_field(rpc::field(n,"endLine",6)) ||
       !rpc::unsigned_field(rpc::field(n,"endColumn",7)) || !rpc::string_field(rpc::field(n,"instructionReference",8)) ||
       !rpc::unsigned_field(rpc::field(n,"offset",9)) { return false; }
    let src .= rpc::field(n,"source",3);
    !rpc::nonnull(src) || source(src)
}

fn breakpoint_reply(body: json::WireNode?) -> bool {
    if !rpc::layout(body,1) { return false; }
    let list .= rpc::field(body,"breakpoints",0);
    if !rpc::nonnull(list) { return true; }
    if !rpc::array(list) { return false; }
    var item .= rpc::first(list);
    while item {
        if !breakpoint(item) { return false; }
        item .= item.next;
    }
    true
}
