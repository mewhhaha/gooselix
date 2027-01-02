// helix-term/src/compositor.rs::last_picker for pickers whose rows and
// actions belong to the services. Completions replace the live menu, so a
// closed picker needs its own copy.
namespace svc;
import std;
import lsp.lib;
import lsp.state;
import lsp.buffer;
import lsp.result;

struct LastMenu {
    path: u8[..4096] = "",
    scratch: i64 = -1,
    editor_revision: i64 = -1,
    located: bool = false,
}
var last_menu = Menu {};
var last_context = LastMenu {};

fn copy_menu(dst: Menu&, src: const Menu&) {
    dst.items.clear();
    dst.items.append(src.items);
    dst.data.clear();
    dst.data.append(src.data);
    dst.version = src.version;
    dst.dynamic_symbols = src.dynamic_symbols;
    dst.syntax_search = src.syntax_search;
    dst.changed_files = src.changed_files;
}

// The menus of pickers that a later layer covers, in the order of those
// layers. The editor says when a menu is open. The one that replaces it
// keeps a spare copy, as the answer that brings it may cover the picker.
struct MenuLayer { items: i64, data: i64, version: i64, dynamic_symbols: bool, syntax_search: bool, changed_files: bool }
root struct Menus { layers: MenuLayer[>..] = [], items: Item[>..] = [], data: u8[>..] = [] }
var spare_menu = Menu {};
var beneath = Menus {};
var lifted = Menus {};
var picker_open = false;

fn menu_open(open: bool) { picker_open = open; }

fn put_menu(menus: Menus&, src: const Menu&) {
    menus.layers.push(MenuLayer { menus.items.len, menus.data.len, src.version, src.dynamic_symbols,
                                  src.syntax_search, src.changed_files });
    menus.items.append(src.items);
    menus.data.append(src.data);
}

fn take_menu(menus: Menus&) {
    let layer = menus.layers[menus.layers.len-1];
    menus.layers.pop_n(1);
    dismiss();
    menu.revision += 1;
    menu.items.append(menus.items[layer.items..]);
    menu.data.append(menus.data[layer.data..]);
    menus.items.pop_n(menus.items.len-layer.items);
    menus.data.pop_n(menus.data.len-layer.data);
    menu.version = layer.version;
    menu.dynamic_symbols = layer.dynamic_symbols;
    menu.syntax_search = layer.syntax_search;
    menu.changed_files = layer.changed_files;
}

// Byte ranges of the current document say so by leaving out the path.
// Name it now, because another document can be active later.
fn keep_menu() {
    copy_menu(last_menu, menu);
    last_context.path.clear();
    if buffer.path.len <= 4096 { last_context.path.append(buffer.path); }
    last_context.scratch = active_scratch;
    last_context.editor_revision = buffer.editor_revision;
    last_context.located = last_context.path.len > 0;
    let a = last_menu.data.len;
    last_menu.data.append(buffer.path);
    let doc = lsp::Document { snapshot_text(), snapshot_rows(), lsp::OffsetEncoding.Utf8 };
    for &item in last_menu.items {
        if item.start < 0 { continue; }
        if item.b == item.a { item.a = a; item.b = last_menu.data.len; }
        else if last_menu.data[item.a..item.b] != buffer.path { continue; }
        let start = lsp::pos_to_lsp_pos(doc, min(item.start, item.end));
        item.row = start.line;
        item.col = start.character;
        item.last_row = lsp::pos_to_lsp_pos(doc, max(item.start, item.end)).line;
    }
}

// An unnamed document cannot be opened again from its rows.
fn reopen_menu() -> bool {
    let same = buffer.path == last_context.path && active_scratch == last_context.scratch;
    let unchanged = same && buffer.editor_revision == last_context.editor_revision;
    if !last_context.located && !unchanged { return false; }
    dismiss();
    copy_menu(menu, last_menu);
    menu.revision += 1;
    if menu.dynamic_symbols { menu.version = buffer.version; }
    else if !same || unchanged { menu.version = -1; }
    true
}
