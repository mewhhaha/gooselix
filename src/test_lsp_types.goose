// Deserialize and reserialize the protocol value on each line. A single
// exclamation point indicates that this type cannot accept the input.
import os;
import json;
import lsp_types.semantic_tokens;
import lsp_types.codec;

fn roundtrip(typename: const u8[:], n: json::WireNode?, out: u8[>..]&) -> bool {
    let tag, known = protocol::lookup(typename);
    if known { return protocol::transcode(tag, n, out); }
    var tokens = lsp::SemanticTokens {};
    if typename == "SemanticTokensEdit" {
        if !lsp::read_token_edit(n, tokens) { return false; }
        lsp::write_token_edit(out, tokens.edits[0], tokens.data);
        return true;
    }
    var shape = lsp::TokenResponse.Full;
    if typename == "SemanticTokensPartialResult" { shape = lsp::TokenResponse.Partial; }
    else if typename == "SemanticTokensDelta" { shape = lsp::TokenResponse.Delta; }
    else if typename == "SemanticTokensResult" || typename == "SemanticTokensRangeResult" {
        shape = lsp::TokenResponse.Result;
    } else if typename == "SemanticTokensFullDeltaResult" { shape = lsp::TokenResponse.FullDeltaResult; }
    else if typename != "SemanticTokens" { return false; }
    if !lsp::read_semantic_tokens(n, shape, tokens) { return false; }
    lsp::write_semantic_tokens(out, tokens);
    true
}

fn fixture(line: const u8[:]) {
    let name, text, found = split_once(line, '\t');
    assert(found);
    var nodes: json::WireNode[>..] = [];
    var strings: u8[>..] = [];
    let root, err = json::parse(text, nodes, strings);
    var out: u8[>..] = [];
    if err.len == 0 && roundtrip(name, root, out) { print(out); }
    else { print("!"); }
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    for line in split(input, '\n') { if line.len > 0 { fixture(line); } }
}
