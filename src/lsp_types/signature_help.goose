// helix-lsp-types/src/signature_help.rs
namespace lsp;

import lsp_types.hover;

fn signature_help(result: json::Node?, out: u8[>..]&) {
    let signatures .= json::member(result, "signatures");
    let index = rpc::integer(result, "activeSignature");
    var sig .= rpc::nth(signatures, index);
    if sig == null { sig .= rpc::first(signatures); }
    guard sig else { return; }
    out.append(rpc::string(sig, "label"));
    let doc .= json::member(sig, "documentation");
    if rpc::nonnull(doc) { out.append("\n\n"); markup(doc, out); }
    let active = rpc::integer(sig, "activeParameter", rpc::integer(result, "activeParameter", -1));
    let parameter .= rpc::nth(json::member(sig, "parameters"), active);
    let explanation .= json::member(parameter, "documentation");
    if rpc::nonnull(explanation) {
        out.append("\n\n");
        let label = rpc::string(parameter, "label");
        if label.len > 0 { format(out, label, " — "); }
        markup(explanation, out);
    }
}
