// helix-lsp-types/src/signature_help.rs
namespace lsp;

import lsp_types.hover;
import lsp.lib;

// Parameter offsets always count UTF-16 code units, even if the server
// negotiated UTF-8 positions for document edits.
fn parameter_label(label: const u8[:], value: json::Node?) -> const u8[:] {
    if !rpc::array(value) { return rpc::text(value); }
    let a = rpc::number(rpc::nth(value, 0), -1);
    let b = rpc::number(rpc::nth(value, 1), -1);
    if a < 0 || b <= a { return ""; }
    var start = -1;
    var at = 0;
    for byte, i in label {
        let n = units(byte, OffsetEncoding.Utf16);
        if n == 0 { continue; }
        if at == a { start = i; }
        if at >= b { return if at == b && start >= 0 { label[start..i] } else { "" }; }
        at += n;
    }
    if at == b && start >= 0 { return label[start..]; }
    ""
}

fn signature_help(result: json::Node?, out: u8[>..]&, show_docs: bool = true) {
    let signatures .= json::member(result, "signatures");
    let index = rpc::integer(result, "activeSignature");
    var sig .= rpc::nth(signatures, index);
    if sig == null { sig .= rpc::first(signatures); }
    guard sig else { return; }
    out.append(rpc::string(sig, "label"));
    if !show_docs { return; }
    let doc .= json::member(sig, "documentation");
    if rpc::nonnull(doc) { out.append("\n\n"); markup(doc, out); }
    let active = rpc::integer(sig, "activeParameter", rpc::integer(result, "activeParameter", 0));
    let parameter .= rpc::nth(json::member(sig, "parameters"), active);
    let explanation .= json::member(parameter, "documentation");
    if rpc::nonnull(explanation) {
        out.append("\n\n");
        let label = parameter_label(rpc::string(sig, "label"), json::member(parameter, "label"));
        if label.len > 0 { format(out, label, " — "); }
        markup(explanation, out);
    }
}
