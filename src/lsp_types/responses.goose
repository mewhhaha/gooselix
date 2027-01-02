// Response types from helix-lsp-types/src/lib.rs, completion.rs, hover.rs, document_symbols.rs,
// document_highlight.rs, document_link.rs, color.rs, inlay_hint.rs, rename.rs,
// code_action.rs and workspace_symbols.rs.
// One malformed entry fails the whole response, as in the Rust deserializer.
namespace lsp;

import lsp_types.lib;
import lsp_types.window;
import lsp_types.workspace_edit;

// The untagged variants of a list response. An outline names each symbol's
// container by nesting instead of by location.
enum Listing { Locations, Links, Symbols, Outline }

fn range_value(span: json::WireNode?) -> bool {
    rpc::layout(span, 2) && show_position(rpc::field(span, "start", 0)) && show_position(rpc::field(span, "end", 1))
}

fn range_field(record: json::WireNode?, key: const u8[:]) -> bool { range_value(json::member(record, key)) }

fn optional_text(record: json::WireNode?, key: const u8[:]) -> bool {
    rpc::string_field(json::member(record, key))
}

fn required_text(record: json::WireNode?, key: const u8[:]) -> bool {
    rpc::string_field(json::member(record, key), true)
}

fn listing(method: const u8[:], first: json::WireNode?) -> Listing {
    let symbols = method == lsp_request::DocumentSymbolRequest;
    if symbols || method == lsp_request::WorkspaceSymbolRequest {
        return if symbols && !rpc::nonnull(json::member(first, "location")) { Listing.Outline }
               else { Listing.Symbols };
    }
    if method != lsp_request::References && json::member(first, "targetUri") != null { Listing.Links }
    else { Listing.Locations }
}

fn listed(form: Listing, item: json::WireNode?) -> bool {
    if form == Listing.Locations { return required_text(item, "uri") && range_field(item, "range"); }
    if form == Listing.Links {
        let origin = !rpc::nonnull(json::member(item, "originSelectionRange")) ||
                     range_field(item, "originSelectionRange");
        return origin && required_text(item, "targetUri") && range_field(item, "targetRange") &&
               range_field(item, "targetSelectionRange");
    }
    let _, kind = json::as_i64(json::member(item, "kind"));
    if !required_text(item, "name") || !kind || !rpc::bool_field(json::member(item, "deprecated")) { return false; }
    if form == Listing.Outline {
        let children .= json::member(item, "children");
        return optional_text(item, "detail") && range_field(item, "range") && range_field(item, "selectionRange") &&
               (!rpc::nonnull(children) || rpc::array(children));
    }
    let place .= json::member(item, "location");
    optional_text(item, "containerName") && required_text(place, "uri") && range_field(place, "range")
}

fn optional_number(record: json::WireNode?, key: const u8[:]) -> bool {
    let value .= json::member(record, key);
    let _, number = json::as_i64(value);
    number || !rpc::nonnull(value)
}

fn documentation(value: json::WireNode?) -> bool {
    let kind = rpc::string(value, "kind");
    rpc::string_field(value) || ((kind == "markdown" || kind == "plaintext") && required_text(value, "value"))
}

// Only the fields that the menu shows are checked. The others stay encoded
// until the item is previewed or accepted.
fn completion_item(item: json::WireNode?) -> bool {
    let tags .= json::member(item, "tags");
    required_text(item, "label") && optional_text(item, "filterText") && optional_text(item, "sortText") &&
        optional_number(item, "kind") && rpc::bool_field(json::member(item, "deprecated")) &&
        rpc::bool_field(json::member(item, "preselect")) && documentation(json::member(item, "documentation")) &&
        (!rpc::nonnull(tags) || rpc::array(tags))
}

fn marked_string(value: json::WireNode?) -> bool {
    rpc::string_field(value, true) || (required_text(value, "language") && required_text(value, "value"))
}

fn hover_result(value: json::WireNode?) -> bool {
    let contents .= json::member(value, "contents");
    if rpc::nonnull(json::member(value, "range")) && !range_field(value, "range") { return false; }
    if rpc::array(contents) {
        var item .= rpc::first(contents);
        while item {
            if !marked_string(item) { return false; }
            item .= item.next;
        }
        return true;
    }
    let kind = rpc::string(contents, "kind");
    marked_string(contents) || ((kind == "markdown" || kind == "plaintext") && required_text(contents, "value"))
}

fn hint_label(value: json::WireNode?) -> bool {
    if !rpc::array(value) { return rpc::string_field(value, true); }
    var part .= rpc::first(value);
    while part {
        if !required_text(part, "value") { return false; }
        part .= part.next;
    }
    true
}

fn color_value(value: json::WireNode?) -> bool {
    for key in ["red", "green", "blue", "alpha"] {
        let _, number = json::as_f64(json::member(value, key));
        if !number { return false; }
    }
    true
}

// One entry of the document highlight, inlay hint, color or link response.
fn annotation(method: const u8[:], item: json::WireNode?) -> bool {
    if method == lsp_request::InlayHintRequest {
        return show_position(json::member(item, "position")) && hint_label(json::member(item, "label")) &&
               rpc::bool_field(json::member(item, "paddingLeft")) &&
               rpc::bool_field(json::member(item, "paddingRight"));
    }
    if !range_field(item, "range") { return false; }
    if method == lsp_request::DocumentColor { return color_value(json::member(item, "color")); }
    method != lsp_request::DocumentLinkRequest || (optional_text(item, "target") && optional_text(item, "tooltip"))
}

fn annotations_result(method: const u8[:], value: json::WireNode?) -> bool {
    // Only the color response is a plain list. The others may be null.
    if !rpc::nonnull(value) && method != lsp_request::DocumentColor { return true; }
    if !rpc::array(value) { return false; }
    var item .= rpc::first(value);
    while item {
        if !annotation(method, item) { return false; }
        item .= item.next;
    }
    true
}

fn command_value(value: json::WireNode?) -> bool {
    let args .= json::member(value, "arguments");
    required_text(value, "title") && required_text(value, "command") && (!rpc::nonnull(args) || rpc::array(args))
}

fn diagnostic_list(value: json::WireNode?) -> bool {
    if !rpc::nonnull(value) { return true; }
    if !rpc::array(value) { return false; }
    var item .= rpc::first(value);
    while item {
        if !range_field(item, "range") || !required_text(item, "message") { return false; }
        item .= item.next;
    }
    true
}

fn code_action(item: json::WireNode?) -> bool {
    if command_value(item) { return true; }
    let edit .= json::member(item, "edit");
    let command .= json::member(item, "command");
    let disabled .= json::member(item, "disabled");
    required_text(item, "title") && optional_text(item, "kind") && rpc::bool_field(json::member(item, "isPreferred")) &&
        diagnostic_list(json::member(item, "diagnostics")) && (!rpc::nonnull(edit) || workspace_edit(edit)) &&
        (!rpc::nonnull(command) || command_value(command)) &&
        (!rpc::nonnull(disabled) || required_text(disabled, "reason"))
}
