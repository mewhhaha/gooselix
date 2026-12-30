// helix-lsp-types/src/signature_help.rs
namespace lsp;

import lsp_types.hover;
import lsp.lib;

// Parameter offsets always count UTF-16 code units, even if the server
// negotiated UTF-8 positions for document edits.
fn parameter_offsets(label: const u8[:], value: json::Node?) -> i64, i64 {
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

fn parameter_label(label: const u8[:], value: json::Node?) -> const u8[:] {
    if !rpc::array(value) { return rpc::text(value); }
    let a, b = parameter_offsets(label, value);
    if a < 0 { return ""; }
    label[a..b]
}

fn parameter_span(result: json::Node?, sig: json::Node?) -> i64, i64 {
    let label = rpc::string(sig, "label");
    let active = rpc::integer(sig, "activeParameter", rpc::integer(result, "activeParameter", 0));
    if active < 0 { return -1, -1; }
    var param .= rpc::first(json::member(sig, "parameters"));
    var cursor = 0;
    var index = 0;
    while param {
        let value .= json::member(param, "label");
        let text = parameter_label(label, value);
        var at = -1;
        if text.len > 0 {
            if rpc::array(value) {
                let a, _ = parameter_offsets(label, value);
                at = a;
            }
            else {
                let start = if index == 0 { max(0, find(label, "(") + 1) } else { cursor };
                let delta = find(label[start..], text);
                if delta >= 0 { at = start + delta; }
                else { at = find(label, text); }
            }
        }
        if index == active {
            if at >= 0 { return at, at + text.len; }
            break;
        }
        if at >= 0 { cursor = at + text.len; }
        index++;
        param .= param.next;
    }
    return -1, -1;
}

fn signature_help(result: json::Node?, out: u8[>..]&, show_docs: bool = true, selected: i64 = -1) {
    let signatures .= json::member(result, "signatures");
    let index = if selected >= 0 { selected } else { rpc::integer(result, "activeSignature") };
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
