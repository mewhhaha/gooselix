// helix-lsp-types/src/completion.rs
namespace lsp;

import lsp.lib;
import core.completion;
import stdx.uri;

// helix-term/src/ui/completion.rs renders either form of deprecation.
// A color completion can carry its swatch as the last seven bytes in a
// plain string or MarkupContent. Keep textual labels unchanged for filtering.
fn completion_style(item: json::WireNode?, kind: i64) -> i64 {
    var deprecated = rpc::boolean(item, "deprecated");
    var tag .= rpc::first(json::member(item, "tags"));
    while tag {
        if rpc::number(tag) == 1 { deprecated = true; break; }
        tag .= tag.next;
    }
    let fallback = if deprecated { -2 } else { -1 };
    if kind != 16 { return fallback; }
    let docs .= json::member(item, "documentation");
    let value = if rpc::object(docs) { rpc::string(docs, "value") } else { rpc::text(docs) };
    if value.len < 7 || value[value.len - 7] != '#' { return fallback; }
    var rgb = 0;
    for c in value[value.len - 6..] {
        let digit = ascii::hex_value(c);
        if digit < 0 { return fallback; }
        rgb = 16 * rgb + digit;
    }
    if deprecated { rgb + 0x1000000 } else { rgb }
}

fn completion_kind(number: i64) -> const u8[:] {
    let names: const u8[:][26] = [
        "", "text", "method", "function", "constructor", "field", "variable", "class", "interface",
        "module", "property", "unit", "value", "enum", "keyword", "snippet", "color", "file",
        "reference", "folder", "enum_member", "constant", "struct", "event", "operator", "type_param"
    ];
    if number < 0 || number >= names.len { return ""; }
    names[number]
}

// An active menu can outlive its request while the user continues typing
// at one or more cursor gaps. Positions stay in the provider's negotiated
// encoding until they have been mapped to the current document.
struct CompletionShift { line: i64, original: i64, current: i64 }

fn completion_position(pos: Position, offsets: const CompletionShift[:], after: bool) -> Position {
    // An insertion exactly at the range start belongs to the right side.
    // For the end, include it in the replacement. Other lines never shift.
    var low = 0;
    var high = offsets.len;
    while low < high {
        let mid = low + (high - low) / 2;
        let s = offsets[mid];
        if s.line < pos.line || (s.line == pos.line && (s.original < pos.character ||
            (after && s.original == pos.character))) { low = mid + 1; }
        else { high = mid; }
    }
    var column = pos.character;
    if low > 0 && offsets[low - 1].line == pos.line {
        column += offsets[low - 1].current - offsets[low - 1].original;
    }
    if low < offsets.len && offsets[low].line == pos.line { column = min(column, offsets[low].current); }
    Position { pos.line, column }
}

fn shifted_completion(range: Range, offsets: const CompletionShift[:]) -> Range {
    Range { completion_position(range.start, offsets, false), completion_position(range.end, offsets, true) }
}

// What an item inserts. A server's textEdit is located: other cursors replace
// the same text around them. Otherwise each cursor replaces its own word.
struct CompletionEdit {
    range: hx::Range, text: const u8[:], snippet: bool = false, located: bool = false,
}

// The CompletionItemKind and the InsertTextFormat of a snippet.
const SNIPPET_KIND: i64 = 15;
const SNIPPET_FORMAT: i64 = 2;

fn completion_edit(doc: Document, item: json::WireNode?, cursor: i64, replace: bool,
                   offsets: const CompletionShift[:] = []) -> CompletionEdit {
    let is_snippet = rpc::integer(item, "kind") == SNIPPET_KIND ||
                     rpc::integer(item, "insertTextFormat") == SNIPPET_FORMAT;
    let nothing = CompletionEdit { hx::point(-1), "", .. };
    let edit .= json::member(item, "textEdit");
    let new_text, ok = json::as_string(json::member(edit, "newText"));
    if ok {
        let r = if json::member(edit, "range") != null { read_range(json::member(edit, "range")) }
                else if replace { read_range(json::member(edit, "replace")) }
                else { read_range(json::member(edit, "insert")) };
        let mapped = lsp_range_to_range(doc, shifted_completion(r, offsets));
        // Neither an edit outside of the document nor an empty snippet, which
        // Helix cannot parse, changes anything.
        if mapped.anchor < 0 || (is_snippet && new_text.len == 0) { return nothing; }
        return CompletionEdit { mapped, new_text, is_snippet, true };
    }
    let fallback = find_completion_range(doc.text, replace, cursor);
    let insert, given = json::as_string(json::member(item, "insertText"));
    let text = if given { insert } else { rpc::string(item, "label") };
    if is_snippet && text.len == 0 { return nothing; }
    CompletionEdit { fallback, text, is_snippet, false }
}

fn read_edits(nodes: json::WireNode?, out: TextEdit[>..]&) -> bool {
    var valid = true;
    var entry .= rpc::first(nodes);
    while entry {
        let text, ok = json::as_string(json::member(entry, "newText"));
        let range = read_range(json::member(entry, "range"));
        // LSP positions use unsigned 32-bit coordinates. A structurally
        // valid reversed span is handled separately after position mapping.
        if !ok || range.start.line < 0 || range.start.character < 0 || range.end.line < 0 || range.end.character < 0 ||
           range.start.line > 4294967295 || range.start.character > 4294967295 ||
           range.end.line > 4294967295 || range.end.character > 4294967295 {
            valid = false;
        } else { out.push(TextEdit { range, text }); }
        entry .= entry.next;
    }
    valid
}
