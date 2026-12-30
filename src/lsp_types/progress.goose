// helix-lsp-types/src/progress.rs. ProgressToken is a NumberOrString.
// An empty ID, a decimal string and the corresponding i32 are distinct.
namespace lsp;

import lsp.jsonrpc;

struct ProgressToken {
    name: const u8[:] = "",
    number: i64 = 0,
    numeric: bool = false,
}

fn progress_token(params: json::WireNode?, create: bool) -> ProgressToken,bool {
    var token .= json::member(params,"token");
    if rpc::array(params) {
        let n = if create { 1 } else { 2 };
        if rpc::nth(params,n-1) == null || rpc::nth(params,n) != null { return ProgressToken {},false; }
        token .= rpc::first(params);
    }
    let name,string = json::as_string(token);
    if string { return ProgressToken { name:name, .. },true; }
    let id,numeric = json::as_i64(token);
    return ProgressToken { number:id,numeric:true, .. },numeric && id >= -2147483648 && id <= 2147483647;
}

// Internally tagged Serde enums also accept a numeric variant index.
fn progress_kind(value: json::WireNode?) -> const u8[:] {
    let tag .= json::member(value,"kind");
    let number,numeric = json::as_i64(tag);
    if numeric {
        if number == 0 { return "begin"; }
        if number == 1 { return "report"; }
        if number == 2 { return "end"; }
        return "";
    }
    rpc::text(tag)
}

// Validate the whole tagged variant before mutating the progress map.
// An end notification only consumes the optional message. Extra fields are ignored.
fn progress_value(params: json::WireNode?) -> json::WireNode?,const u8[:] {
    var value .= json::member(params,"value");
    if rpc::array(params) { value .= rpc::nth(params,1); }
    let kind = progress_kind(value);
    let message .= json::member(value,"message");
    let _,text = json::as_string(message);
    if !text && rpc::nonnull(message) { return null,""; }
    if kind == "end" { return value,kind; }
    if kind == "begin" {
        let _,title = json::as_string(json::member(value,"title"));
        if !title { return null,""; }
    } else if kind != "report" { return null,""; }
    let cancel .= json::member(value,"cancellable");
    let _,boolean = json::as_bool(cancel);
    if !boolean && rpc::nonnull(cancel) { return null,""; }
    let percentage .= json::member(value,"percentage");
    if rpc::nonnull(percentage) {
        let number,valid = json::as_i64(percentage);
        if !valid || number < 0 || number > 4294967295 { return null,""; }
    }
    return value,kind;
}
