// Picker and goto integration from helix-term/src/commands/lsp.rs.
namespace svc;

import lsp.diagnostics;
import lsp_types.document_symbols;
import vcs.git;
import core.structure;

fn encoding_id(enc: lsp::OffsetEncoding) -> i64 {
    match enc { Utf8 => 8, Utf16 => 16, Utf32 => 32, }
}

fn location_item(c: Connection, loc: lsp::Location, file: const u8[:]) -> Item {
    if file == buffer.path {
        let r = lsp::lsp_range_to_range(current_document(c), loc.range);
        if r.anchor >= 0 { return Item { start: r.anchor, end: r.head, .. }; }
    }
    Item { row: max(0, loc.range.start.line), col: max(0, loc.range.start.character),
           index: encoding_id(c.client.encoding), .. }
}

fn open_location(item: Item, path: const u8[:]) {
    if item.start >= 0 || item.index == 0 { open_item(item, path); return; }
    var col = item.col;
    if item.index != 8 && col > 0 {
        var text: u8[>..] = [];
        if read_target(path, text) {
            var offsets: i64[>..] = [];
            lsp::index_document(text, offsets);
            let enc = if item.index == 16 { lsp::OffsetEncoding.Utf16 } else { lsp::OffsetEncoding.Utf32 };
            let doc = lsp::Document { text, offsets, enc };
            if item.row < offsets.len {
                col = lsp::lsp_pos_to_pos(doc, lsp::Position { item.row, col }) - offsets[item.row];
            }
        }
    }
    jump(path, item.row, col);
}

fn goto_locations(c: Connection, items: json::Node?) {
    begin_menu("Locations", buffer.version);
    append_locations(c, items);
    finish_locations();
}

fn append_locations(c: Connection, items: json::Node?) {
    let is_array = rpc::array(items);
    var node .= if is_array { rpc::first(items) } else { items };
    while node {
        let location = lsp::read_location(node);
        var file: u8[>..] = [];
        if lsp::decode_uri(location.uri, file) {
            var label: u8[>..] = [];
            format(label, path::relative(file, buffer.cwd), ":", location.range.start.line + 1,
                   ":", location.range.start.character + 1);
            add_item(label, location_item(c, location, file), file);
        }
        if !is_array { break; }
        node .= node.next;
    }
}

fn finish_locations() {
    if menu.items.len == 0 { status("No locations found"); }
    else if menu.items.len == 1 {
        let item = menu.items[0];
        result.menu.clear();
        open_location(item, menu.data[item.a..item.b]);
        dismiss();
    }
}

fn symbol_picker(c: Connection, items: json::Node?, workspace: bool) {
    begin_menu(if workspace { "Workspace symbols" } else { "Symbols" }, buffer.version);
    append_symbols(c, items, workspace);
    if menu.items.len == 0 { status("No symbols found"); }
}

fn append_symbols(c: Connection, items: json::Node?, workspace: bool) {
    lsp::each_symbol(items, buffer.uri) { name, kind, loc =>
        var file: u8[>..] = [];
        if lsp::decode_uri(loc.uri, file) {
            var label: u8[>..] = [];
            format(label, name, "  ", kind, "  ");
            if workspace { format(label, path::relative(file, buffer.cwd), ":"); }
            format(label, loc.range.start.line + 1);
            add_item(label, location_item(c, loc, file), file);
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
        var label: u8[>..] = [];
        format(label, text[p..symbol.name_end], "  ", kind, "  ");
        if workspace { format(label, path::relative(file, buffer.cwd), ":"); }
        format(label, row + 1);
        if file == buffer.path {
            add_item(label, Item { start: p, end: symbol.name_end, .. });
        } else {
            add_item(label, Item { row: row, col: p - hx::line_start(text, p), .. }, file);
        }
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
    begin_menu(if workspace { "Workspace symbols" } else { "Symbols" }, buffer.version);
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
            if read_file(full, text) && find(text, "\x00") < 0 { syntax_items(full, text, true); }
        }
    }
    if menu.items.len == 0 { status("No symbols found"); }
}
