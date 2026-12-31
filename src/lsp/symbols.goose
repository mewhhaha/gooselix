// Picker and goto integration from helix-term/src/commands/lsp.rs.
namespace svc;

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

// The document can change before the location is opened, so keep the
// server's positions and convert them against the text at that time.
fn location_item(c: Connection, loc: lsp::Location) -> Item {
    Item { row: max(0, loc.range.start.line), col: max(0, loc.range.start.character),
           last_row: loc.range.end.line, last_col: loc.range.end.character,
           index: encoding_id(c.client.encoding), .. }
}

fn valid_target(text: const u8[:], item: Item) -> bool {
    item.start < text.len && item.end <= text.len && (text[item.start] & 0xc0) != 0x80 &&
    (item.end == text.len || (text[item.end] & 0xc0) != 0x80)
}

// Like jump_to_location, open the file even if the range is outside it. The
// selection runs backwards so that the cursor sits on the start of the symbol.
fn open_location(item: Item, path: const u8[:]) {
    result.show_diagnostic = item.show_diagnostic;
    if path.len == 0 { open_item(item, path); return; }
    if item.start < 0 && item.index == 0 { open_item(item, path); return; }
    var text: u8[>..] = [];
    var readable = read_target(path, text);
    if !readable && !path::metadata(path).exists {
        // The editor opens a missing file with a single line break.
        text.push('\n');
        readable = true;
    }
    if item.start >= 0 {
        if item.kind == ItemKind.Symbol && (!readable || !valid_target(text, item)) {
            status("The location you jumped to does not exist anymore because the file has changed.",
                   event::Severity.Error);
            return;
        }
        visit(path);
        reveal(hx::range(item.start, item.end));
        return;
    }
    visit(path);
    if !readable { return; }
    var offsets: i64[>..] = [];
    lsp::index_document(text, offsets);
    let enc = if item.index == 16 { lsp::OffsetEncoding.Utf16 }
              else if item.index == 8 { lsp::OffsetEncoding.Utf8 } else { lsp::OffsetEncoding.Utf32 };
    let doc = lsp::Document { text, offsets, enc };
    let r = lsp::lsp_range_to_range(doc, lsp::Range { lsp::Position { item.row, item.col },
                                                       lsp::Position { item.last_row, item.last_col } });
    if r.anchor >= 0 && r.head >= 0 { reveal(hx::range(r.head, r.anchor)); }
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

fn syntax_picker(workspace: bool, missing: const u8[:]) {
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
    } else {
        let _ = scan_tags(buffer.path, snapshot_text(), buffer.language, false);
        if scan.rows.len == 0 && !ts::available(buffer.language) {
            stop_tags();
            status(missing, event::Severity.Error);
            return;
        }
    }
    tag_menu(workspace, false);
    stop_tags();
}
