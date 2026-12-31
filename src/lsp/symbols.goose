// Picker and goto integration from helix-term/src/commands/lsp.rs.
namespace svc;

import lsp.position_cache;
import lsp.diagnostics;
import lsp_types.document_symbols;
import lsp.tags;
import core.syntax.recognized;

fn encoding_id(enc: lsp::OffsetEncoding) -> i64 {
    match enc { Utf8 => 8, Utf16 => 16, Utf32 => 32, }
}

// File previews use inclusive zero-based rows. Prefer cached byte ranges
// for local symbols and diagnostics. External locations keep LSP rows.
fn picker_target(index: i64, file: u8[>..]&) -> i64, i64 {
    if index < 0 || index >= menu.items.len { return -1, -1; }
    let item = menu.items[index];
    if item.kind != ItemKind.Jump && item.kind != ItemKind.Symbol &&
       item.kind != ItemKind.Thread && item.kind != ItemKind.Frame { return -1, -1; }
    let path = menu.data[item.a..item.b];
    if item.start >= 0 && (path.len == 0 || path == buffer.path) {
        let doc = lsp::Document { snapshot_text(), buffer.starts, lsp::OffsetEncoding.Utf8 };
        let row = lsp::pos_to_lsp_pos(doc, min(item.start, item.end)).line;
        let last = lsp::pos_to_lsp_pos(doc, max(item.start, item.end)).line;
        file.append(buffer.path);
        return row, last;
    }
    if path.len == 0 { return -1, -1; }
    file.append(path);
    return item.row, max(item.row, item.last_row);
}

fn location_item(c: Connection, loc: lsp::Location, file: const u8[:]) -> Item {
    var cursor = lsp::PositionCursor {};
    location_item(c, loc, file, cursor)
}

fn location_item(c: Connection, loc: lsp::Location, file: const u8[:], cursor: lsp::PositionCursor&) -> Item {
    if file == buffer.path {
        let doc = current_document(c);
        let start = lsp::cached_position(doc, loc.range.start, cursor);
        let end = lsp::cached_position(doc, loc.range.end, cursor);
        // Keep the cursor at the start of the selected symbol.
        if start >= 0 && end >= 0 { return Item { start: end, end: min(start, end), .. }; }
    }
    Item { row: max(0, loc.range.start.line), col: max(0, loc.range.start.character),
           last_row: loc.range.end.line, last_col: loc.range.end.character,
           index: encoding_id(c.client.encoding), .. }
}

fn open_location(item: Item, path: const u8[:]) {
    result.show_diagnostic = item.show_diagnostic;
    if item.start >= 0 {
        if path.len != 0 && path != buffer.path {
            if item.kind == ItemKind.Symbol {
                var text: u8[>..] = [];
                if !read_target(path, text) || item.start >= text.len || item.end > text.len ||
                   (text[item.start] & 0xc0) == 0x80 || (item.end < text.len && (text[item.end] & 0xc0) == 0x80) {
                    status("The location you jumped to does not exist anymore because the file has changed.",
                           event::Severity.Error);
                    return;
                }
            }
            jump(path, item.row, item.col);
            select(hx::range(item.start, item.end));
        } else { open_item(item, path); }
        return;
    }
    if item.index == 0 { open_item(item, path); return; }
    var col = item.col;
    if item.last_row >= 0 || (item.index != 8 && col > 0) {
        var text: u8[>..] = [];
        if read_target(path, text) {
            var offsets: i64[>..] = [];
            lsp::index_document(text, offsets);
            let enc = if item.index == 16 { lsp::OffsetEncoding.Utf16 }
                      else if item.index == 8 { lsp::OffsetEncoding.Utf8 } else { lsp::OffsetEncoding.Utf32 };
            let doc = lsp::Document { text, offsets, enc };
            if item.row < lsp::indexed_lines(offsets) {
                let start = lsp::lsp_pos_to_pos(doc, lsp::Position { item.row, col });
                col = start - lsp::indexed_start(text, offsets, item.row);
                if item.last_row >= 0 && item.last_col >= 0 {
                    let end = lsp::lsp_pos_to_pos(doc, lsp::Position { item.last_row, item.last_col });
                    if end >= start { select(hx::range(end, start)); }
                }
            }
        }
    }
    jump(path, item.row, col);
}

fn goto_locations(c: Connection, items: json::WireNode?, method: const u8[:] = "") {
    begin_menu("Locations", buffer.version);
    append_locations(c, items);
    finish_locations(method);
}

fn append_locations(c: Connection, items: json::WireNode?) {
    var cursor = lsp::PositionCursor {};
    let is_array = rpc::array(items);
    var node .= if is_array { rpc::first(items) } else { items };
    while node {
        let location = lsp::read_location(node);
        var file: u8[>..] = [];
        if lsp::decode_uri(location.uri, file) {
            var label: u8[>..] = [];
            format(label, path::relative(file, buffer.cwd), ":", location.range.start.line + 1);
            add_item(label, location_item(c, location, file, cursor), file);
        }
        if !is_array { break; }
        node .= node.next;
    }
}

fn location_error(method: const u8[:]) -> bool {
    if method == lsp_request::GotoDefinition { status("No definition found.", event::Severity.Error); }
    else if method == lsp_request::GotoDeclaration { status("No declaration found.", event::Severity.Error); }
    else if method == lsp_request::GotoImplementation { status("No implementation found.", event::Severity.Error); }
    else if method == lsp_request::GotoTypeDefinition { status("No type definition found.", event::Severity.Error); }
    else if method == lsp_request::References { status("No references found.", event::Severity.Error); }
    else { return false; }
    true
}

fn finish_locations(method: const u8[:]) {
    if menu.items.len == 0 {
        if !location_error(method) { status("No location found.", event::Severity.Error); }
    }
    else if menu.items.len == 1 {
        let item = menu.items[0];
        result.menu.clear();
        open_location(item, menu.data[item.a..item.b]);
        dismiss();
    }
}

// A dynamic picker is identified by its generation as well as by the
// document revision. A late server reply cannot reopen a closed picker or
// replace the rows of a newer query.
var symbol_query: u8[>..] = [];
var symbol_generation: i64 = 3;
var symbol_due = event::Debounce {};
var symbol_pending = false;

fn begin_symbols(workspace: bool, refresh: bool) {
    begin_menu(if workspace { "Workspace symbols" } else { "Symbols" }, buffer.version);
    menu.dynamic_symbols = refresh;
    result.dynamic_symbols = refresh;
    result.refresh_menu = refresh;
    result.preview = true;
}

fn start_workspace_symbols() {
    symbol_query.clear();
    symbol_pending = false;
    symbol_generation++;
    event::dismiss(symbol_due);
    begin_symbols(true, true);
    result.refresh_menu = false;
    result.empty_menu = true;
}

fn current_symbols(context: i64) -> bool {
    context == 0 || (context == symbol_generation && menu.dynamic_symbols && menu.version == buffer.version)
}

fn finish_symbols() {
    if menu.dynamic_symbols { symbol_pending = false; }
    if menu.items.len > 0 { return; }
    result.empty_menu = true;
}

fn symbol_picker(c: Connection, items: json::WireNode?, workspace: bool, context: i64 = 0) {
    if !current_symbols(context) { return; }
    begin_symbols(workspace, context != 0);
    append_symbols(c, items, workspace);
    finish_symbols();
}

fn append_symbols(c: Connection, items: json::WireNode?, workspace: bool) {
    var cursor = lsp::PositionCursor {};
    lsp::each_symbol(items, buffer.uri) { name, kind, container, loc =>
        var file: u8[>..] = [];
        if lsp::decode_uri(if workspace { loc.uri } else { buffer.uri[..] }, file) {
            let item = location_item(c, loc, file, cursor);
            if workspace { add_row([kind, name, container, path::relative(file, buffer.cwd)], item, file); }
            else { add_row([kind, name, container], item, file); }
        }
    };
}

fn syntax_picker(workspace: bool, missing: const u8[:] = "Syntax tree is not available on this buffer") {
    stop_tags();
    if !workspace && !syntax::recognized(syntax::language_id(buffer.language)) {
        status(missing, event::Severity.Error);
        return;
    }
    if workspace {
        symbol_generation++;
        symbol_pending = false;
        symbol_query.clear();
        event::dismiss(symbol_due);
    } else { let _ = scan_tags(buffer.path, snapshot_text(), buffer.language, false); }
    tag_menu(workspace, false);
    stop_tags();
}
