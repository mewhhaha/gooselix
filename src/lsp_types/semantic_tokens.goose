// helix-lsp-types/src/semantic_tokens.rs. The LSP wire format is a flat
// array of unsigned integers. Starts and delete counts in a delta are
// indices into that array, not indices into the decoded token list.
namespace lsp;
import lsp_types.lib;

const TOKEN_FORMAT_RELATIVE = "relative";
let SEMANTIC_TYPES: const u8[:][23] = [
    "namespace", "type", "class", "enum", "interface", "struct", "typeParameter",
    "parameter", "variable", "property", "enumMember", "event", "function",
    "method", "macro", "keyword", "modifier", "comment", "string", "number",
    "regexp", "operator", "decorator"
];
let SEMANTIC_MODIFIERS: const u8[:][10] = [
    "declaration", "definition", "readonly", "static", "deprecated", "abstract",
    "async", "modification", "documentation", "defaultLibrary"
];

struct SemanticToken {
    delta_line: u32,
    delta_start: u32,
    length: u32,
    token_type: u32,
    token_modifiers_bitset: u32,
}

// Edits share one token arena per response. An absent replacement and
// an explicitly empty one have distinct serialized representations.
struct SemanticTokensEdit {
    start: u32,
    delete_count: u32,
    has_data: bool,
    first: i64,
    count: i64,
}

root struct SemanticTokens {
    has_id: bool = false,
    result_id: u8[>..] = [],
    delta: bool = false,
    data: SemanticToken[>..] = [],
    edits: SemanticTokensEdit[>..] = [],
}

fn token_uint(n: json::WireNode?) -> u32, bool {
    let v, ok = json::as_i64(n);
    if !ok || v < 0 || v > 4294967295 { return 0, false; }
    return v as u32, true;
}

fn read_tokens(n: json::WireNode?, out: SemanticToken[>..]&) -> bool {
    if !rpc::array(n) { return false; }
    var item .= rpc::first(n);
    let at = out.len;
    while item {
        var fields: u32[5] = [0;5];
        for i in 5 {
            let v, ok = token_uint(item);
            if !ok || item == null {
                out.pop_n(out.len-at);
                return false;
            }
            fields[i] = v;
            item .= item.next;
        }
        out.push(SemanticToken { fields[0], fields[1], fields[2], fields[3], fields[4] });
    }
    true
}

fn read_token_edit(n: json::WireNode?, out: SemanticTokens&) -> bool {
    let start, found = token_uint(json::member(n, "start"));
    let count, ok = token_uint(json::member(n, "deleteCount"));
    if !found || !ok { return false; }
    let raw .= json::member(n, "data");
    let at = out.data.len;
    let has_data = rpc::nonnull(raw);
    if has_data && !read_tokens(raw, out.data) { return false; }
    out.edits.push(SemanticTokensEdit { start, count, has_data, at, out.data.len-at });
    true
}

enum TokenResponse { Full, Partial, Delta, Result, FullDeltaResult }

fn read_semantic_tokens(n: json::WireNode?, shape: TokenResponse, out: SemanticTokens&) -> bool {
    out.result_id.clear();
    out.data.clear();
    out.edits.clear();
    out.has_id = false;
    out.delta = false;
    if !rpc::object(n) { return false; }
    let id .= json::member(n, "resultId");
    let value, present = json::as_string(id);
    let valid_id = present || !rpc::nonnull(id);
    let choice = shape == TokenResponse.FullDeltaResult;
    if shape != TokenResponse.Delta && (!choice || valid_id) &&
       read_tokens(json::member(n, "data"), out.data) {
        // Serde tries the full result first, then an untagged partial.
        if shape == TokenResponse.Partial { return true; }
        if !valid_id && shape != TokenResponse.Result { out.data.clear(); return false; }
    } else {
        if !choice && (shape != TokenResponse.Delta || !valid_id) { return false; }
        let edits .= json::member(n, "edits");
        if !rpc::array(edits) { return false; }
        var cur .= rpc::first(edits);
        while cur {
            if !read_token_edit(cur, out) {
                out.data.clear();
                out.edits.clear();
                return false;
            }
            cur .= cur.next;
        }
        out.delta = true;
    }
    out.has_id = present;
    if present { out.result_id.append(value); }
    true
}

fn write_tokens(out: u8[>..]&, tokens: const SemanticToken[:]) {
    out.push('[');
    for token, i in tokens {
        if i > 0 { out.push(','); }
        format(out, token.delta_line, ",", token.delta_start, ",", token.length, ",",
               token.token_type, ",", token.token_modifiers_bitset);
    }
    out.push(']');
}

fn write_token_edit(out: u8[>..]&, edit: SemanticTokensEdit, data: const SemanticToken[:]) {
    format(out, "{\"start\":", edit.start, ",\"deleteCount\":", edit.delete_count);
    if edit.has_data {
        out.append(",\"data\":");
        write_tokens(out, data[edit.first..edit.first+edit.count]);
    }
    out.push('}');
}

fn write_semantic_tokens(out: u8[>..]&, response: const SemanticTokens&) {
    out.push('{');
    if response.has_id {
        json::format_key(out, "resultId");
        json::format_string(out, response.result_id);
        out.push(',');
    }
    if response.delta {
        out.append("\"edits\":[");
        for edit, i in response.edits {
            if i > 0 { out.push(','); }
            write_token_edit(out, edit, response.data);
        }
        out.push(']');
    } else {
        json::format_key(out, "data");
        write_tokens(out, response.data);
    }
    out.push('}');
}
