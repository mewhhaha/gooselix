// helix-lsp-types/src/window.rs and lib.rs. Validate complete request
// bodies before presenting an action or installing a registration.
namespace lsp;

import lsp_types.lib;

fn message_params(params: json::WireNode?, request: bool) -> bool {
    if !rpc::layout(params, if request { 3 } else { 2 }) { return false; }
    let level, number = json::as_i64(rpc::field(params, "type", 0));
    if !number || level < -2147483648 || level > 2147483647 ||
       !rpc::string_field(rpc::field(params, "message", 1), true) { return false; }
    if !request { return true; }
    let actions .= rpc::field(params, "actions", 2);
    if !rpc::nonnull(actions) { return true; }
    if !rpc::array(actions) { return false; }
    var item .= rpc::first(actions);
    while item {
        // MessageActionItem has flattened extra properties and requires
        // a map. Preserve those properties when the action is selected.
        if !rpc::string_field(json::member(item, "title"), true) { return false; }
        item .= item.next;
    }
    true
}

fn show_position(pos: json::WireNode?) -> bool {
    if !rpc::layout(pos, 2) { return false; }
    let line, ok = json::as_i64(rpc::field(pos, "line", 0));
    let column, valid = json::as_i64(rpc::field(pos, "character", 1));
    ok && valid && line >= 0 && line <= 4294967295 && column >= 0 && column <= 4294967295
}

fn show_document_params(params: json::WireNode?) -> bool {
    if !rpc::layout(params, 4) || !rpc::string_field(rpc::field(params, "uri", 0), true) ||
       !rpc::bool_field(rpc::field(params, "external", 1)) || !rpc::bool_field(rpc::field(params, "takeFocus", 2)) {
        return false;
    }
    let span .= rpc::field(params, "selection", 3);
    !rpc::nonnull(span) || (rpc::layout(span, 2) && show_position(rpc::field(span, "start", 0)) &&
                            show_position(rpc::field(span, "end", 1)))
}

fn configuration_params(params: json::WireNode?) -> bool {
    let list .= rpc::field(params, "items", 0);
    if !rpc::layout(params, 1) || !rpc::array(list) { return false; }
    var item .= rpc::first(list);
    while item {
        if !rpc::layout(item, 2) || !rpc::string_field(rpc::field(item, "scopeUri", 0)) ||
           !rpc::string_field(rpc::field(item, "section", 1)) { return false; }
        item .= item.next;
    }
    true
}

fn registration_items(params: json::WireNode?, enable: bool) -> json::WireNode? {
    // unregisterations is the field name in the pinned protocol.
    let key = if enable { "registrations" } else { "unregisterations" };
    let list .= rpc::field(params, key, 0);
    if !rpc::layout(params, 1) || !rpc::array(list) { return null; }
    var item .= rpc::first(list);
    while item {
        if !rpc::layout(item, if enable { 3 } else { 2 }) ||
           !rpc::string_field(rpc::field(item, "id", 0), true) ||
           !rpc::string_field(rpc::field(item, "method", 1), true) { return null; }
        item .= item.next;
    }
    list
}
