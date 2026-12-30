// Picker and goto integration from helix-term/src/commands/lsp.rs.
namespace svc;

import lsp.diagnostics;
import lsp_types.document_symbols;
import vcs.git;
import core.structure;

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
        let doc = lsp::Document { buffer.text, buffer.starts, lsp::OffsetEncoding.Utf8 };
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
    if file == buffer.path {
        let r = lsp::lsp_range_to_range(current_document(c), loc.range);
        // Keep the cursor at the start of the selected symbol.
        if r.anchor >= 0 { return Item { start: r.head, end: r.anchor, .. }; }
    }
    Item { row: max(0, loc.range.start.line), col: max(0, loc.range.start.character),
           last_row: loc.range.end.line, last_col: loc.range.end.character,
           index: encoding_id(c.client.encoding), .. }
}

fn open_location(item: Item, path: const u8[:]) {
    if item.start >= 0 {
        if path.len != 0 && path != buffer.path {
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
            if item.row < offsets.len {
                let start = lsp::lsp_pos_to_pos(doc, lsp::Position { item.row, col });
                col = start - offsets[item.row];
                if item.last_row >= 0 && item.last_col >= 0 {
                    let end = lsp::lsp_pos_to_pos(doc, lsp::Position { item.last_row, item.last_col });
                    if end >= start { select(hx::range(end, start)); }
                }
            }
        }
    }
    jump(path, item.row, col);
}

fn goto_locations(c: Connection, items: json::Node?, method: const u8[:] = "") {
    begin_menu("Locations", buffer.version);
    append_locations(c, items);
    finish_locations(method);
}

fn append_locations(c: Connection, items: json::Node?) {
    let is_array = rpc::array(items);
    var node .= if is_array { rpc::first(items) } else { items };
    while node {
        let location = lsp::read_location(node);
        var file: u8[>..] = [];
        if lsp::decode_uri(location.uri, file) {
            var label: u8[>..] = [];
            format(label, path::relative(file, buffer.cwd), ":", location.range.start.line + 1);
            add_item(label, location_item(c, location, file), file);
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
    symbol_pending = true;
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

fn symbol_picker(c: Connection, items: json::Node?, workspace: bool, context: i64 = 0) {
    if !current_symbols(context) { return; }
    begin_symbols(workspace, context != 0);
    append_symbols(c, items, workspace);
    finish_symbols();
}

fn append_symbols(c: Connection, items: json::Node?, workspace: bool) {
    lsp::each_symbol(items, buffer.uri) { name, kind, container, loc =>
        var file: u8[>..] = [];
        if lsp::decode_uri(if workspace { loc.uri } else { buffer.uri[..] }, file) {
            let item = location_item(c, loc, file);
            if workspace { add_row([kind, name, container, path::relative(file, buffer.cwd)], item, file); }
            else { add_row([kind, name, container], item, file); }
        }
    };
}

fn syntax_items(file: const u8[:], text: const u8[:], workspace: bool) {
    var symbols: hx::Symbol[>..] = [];
    hx::syntax_symbols(text, symbols);
    var previous = 0;
    var row = 0;
    for symbol in symbols {
        let p = symbol.name_start;
        row += hx::line_number(text[previous..p], p - previous);
        previous = p;
        let kind = if symbol.kind == 'f' { "function" } else if symbol.kind == 't' { "type" } else { "constant" };
        let name = text[p..symbol.name_end];
        let item = Item { start: p, end: symbol.name_end, row: row, last_row: row, .. };
        if workspace {
            let relative = if file.len == 0 { "[scratch]" } else { path::relative(file, buffer.cwd) };
            add_row([kind, name, relative], item, file);
        } else { add_row([kind, name], item); }
    }
}

fn walk_files(root: const u8[:], out: u8[>..]&) {
    var dirs: u8[>..] = [];
    dirs.append(root);
    dirs.push(0);
    var p = 0;
    while p < dirs.len && out.len < 4 * 1024 * 1024 {
        let end = p + find(dirs[p..], "\x00");
        let dir = dirs[p..end];
        var names: u8[>..] = [];
        if list_dir(dir, names) {
            for name in split(names, '\n') {
                if name.len == 0 || name[0] == '.' || name == "node_modules" || name == "target" ||
                   name == "build" || name == "dist" || name == "vendor" { continue; }
                var full: u8[>..] = [];
                path::join(dir, name, full);
                let metadata = path::metadata(full, false);
                if path::regular(metadata) { out.append(full); out.push(0); }
                else if (metadata.mode & 0xf000) == 0x4000 { dirs.append(full); dirs.push(0); }
            }
        }
        p = end + 1;
    }
}

fn syntax_picker(workspace: bool) {
    begin_menu(if workspace { "Syntax workspace symbols" } else { "Syntax symbols" }, buffer.version);
    result.preview = true;
    syntax_items(buffer.path, buffer.text, workspace);
    if workspace {
        var root: u8[>..] = [];
        var files: u8[>..] = [];
        if vcs::get_root(buffer.cwd, root) {
            let _ = vcs::git(root, "ls-files\x00-z\x00--cached\x00--others\x00--exclude-standard", files);
        } else {
            root.append(buffer.cwd);
            walk_files(root, files);
        }
        for file in split(files, '\x00') {
            if file.len == 0 { continue; }
            var full: u8[>..] = [];
            path::join(root, file, full);
            if full == buffer.path || syntax::detect(full, "") < 0 { continue; }
            let metadata = path::metadata(full, false);
            if !path::regular(metadata) || metadata.size > 1024 * 1024 { continue; }
            var text: u8[>..] = [];
            if read_target(full, text) && find(text, "\x00") < 0 { syntax_items(full, text, true); }
        }
    }
    if menu.items.len == 0 { result.empty_menu = true; }
}
