// helix-lsp-types/src/signature_help.rs
namespace lsp;

import lsp_types.hover;
import lsp.lib;

// Parameter offsets always count UTF-16 code units, even if the server
// negotiated UTF-8 positions for document edits.
fn parameter_offsets(label: const u8[:], value: json::WireNode?) -> i64, i64 {
    let a = rpc::number(rpc::nth(value, 0), -1);
    let b = rpc::number(rpc::nth(value, 1), -1);
    if a < 0 || b <= a { return -1, -1; }
    var start = -1;
    var at = 0;
    for byte, i in label {
        let n = units(byte, OffsetEncoding.Utf16);
        if n == 0 { continue; }
        if at == a { start = i; }
        if at >= b {
            if at == b && start >= 0 { return start, i; }
            return -1, -1;
        }
        at += n;
    }
    if at == b && start >= 0 { return start, label.len; }
    return -1, -1;
}

fn parameter_label(label: const u8[:], value: json::WireNode?) -> const u8[:] {
    if !rpc::array(value) { return rpc::text(value); }
    let a, b = parameter_offsets(label, value);
    if a < 0 { return ""; }
    label[a..b]
}

fn parameter_span(result: json::WireNode?, sig: json::WireNode?) -> i64, i64 {
    let label = rpc::string(sig, "label");
    let active = rpc::integer(sig, "activeParameter", rpc::integer(result, "activeParameter", 0));
    if active < 0 { return -1, -1; }
    let param .= rpc::nth(json::member(sig, "parameters"), active);
    let value .= json::member(param, "label");
    if rpc::array(value) { return parameter_offsets(label, value); }
    // A plain label denotes the first exact occurrence in the signature.
    // Providers can instead send UTF-16 offsets to distinguish duplicates.
    let text, present = json::as_string(value);
    if !present { return -1, -1; }
    let start = find(label, text);
    if start < 0 { return -1, -1; }
    return start, start + text.len;
}

fn signature_help(result: json::WireNode?, out: u8[>..]&, show_docs: bool = true, selected: i64 = -1) {
    let signatures .= json::member(result, "signatures");
    let index = if selected >= 0 { selected } else { rpc::integer(result, "activeSignature") };
    var sig .= rpc::nth(signatures, index);
    if sig == null { sig .= rpc::first(signatures); }
    guard sig else { return; }
    out.append(rpc::string(sig, "label"));
    if !show_docs { return; }
    let doc .= json::member(sig, "documentation");
    if rpc::nonnull(doc) { out.append("\n\n"); markup(doc, out); }
}
