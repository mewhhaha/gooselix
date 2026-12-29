// helix-lsp-types/src/completion.rs
namespace lsp;

import lsp.lib;
import core.completion;

fn completion_kind(number: i64) -> const u8[:] {
    let names: const u8[:][26] = [
        "", "text", "method", "function", "constructor", "field", "variable", "class", "interface",
        "module", "property", "unit", "value", "enum", "keyword", "snippet", "color", "file",
        "reference", "folder", "enum member", "constant", "struct", "event", "operator", "type parameter"
    ];
    if number < 0 || number >= names.len { return ""; }
    names[number]
}

fn completion_edit(doc: Document, item: json::Node?, cursor: i64, replace: bool) -> hx::Range, const u8[:] {
    let edit .= json::member(item, "textEdit");
    let new_text, ok = json::as_string(json::member(edit, "newText"));
    if ok {
        let r = if json::member(edit, "range") != null { read_range(json::member(edit, "range")) }
                else if replace { read_range(json::member(edit, "replace")) }
                else { read_range(json::member(edit, "insert")) };
        let mapped = lsp_range_to_range(doc, r);
        if mapped.anchor >= 0 { return mapped, new_text; }
    }
    let fallback = find_completion_range(doc.text, replace, cursor);
    let insert = rpc::string(item, "insertText");
    if insert.len > 0 { return fallback, insert; }
    return fallback, rpc::string(item, "label");
}

fn read_edits(nodes: json::Node?, out: TextEdit[>..]&) -> bool {
    var valid = true;
    var entry .= rpc::first(nodes);
    while entry {
        let text, ok = json::as_string(json::member(entry, "newText"));
        let range = read_range(json::member(entry, "range"));
        if !ok || range.start.line < 0 || range.start.character < 0 || range.end.character < 0 ||
           range.end.line < range.start.line ||
           (range.end.line == range.start.line && range.end.character < range.start.character) {
            valid = false;
        } else { out.push(TextEdit { range, text }); }
        entry .= entry.next;
    }
    valid
}
