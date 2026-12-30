// helix-lsp-types/src/progress.rs. ProgressToken is a NumberOrString.
// An empty ID, a decimal string and the corresponding i32 are distinct.
namespace lsp;

import lsp.jsonrpc;

fn progress_token(token: json::WireNode?) -> const u8[:], i64, bool, bool {
    let name,string = json::as_string(token);
    if string { return name,0,false,true; }
    let id,numeric = json::as_i64(token);
    return "",id,true,numeric && id >= -2147483648 && id <= 2147483647;
}
