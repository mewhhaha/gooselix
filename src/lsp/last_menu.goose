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

// Byte ranges of the current document say so by leaving out the path.
// Name it now, because another document can be active later.
fn keep_menu() {
    copy_menu(last_menu,menu);
    last_context.path.clear();
    if buffer.path.len <= 4096 { last_context.path.append(buffer.path); }
    last_context.scratch = active_scratch;
    last_context.editor_revision = buffer.editor_revision;
    last_context.located = last_context.path.len > 0;
    let a = last_menu.data.len;
    last_menu.data.append(buffer.path);
    let doc = lsp::Document { snapshot_text(),snapshot_rows(),lsp::OffsetEncoding.Utf8 };
    for &item in last_menu.items {
        if item.start < 0 { continue; }
        if item.b == item.a { item.a = a; item.b = last_menu.data.len; }
        else if last_menu.data[item.a..item.b] != buffer.path { continue; }
        let start = lsp::pos_to_lsp_pos(doc,min(item.start,item.end));
        item.row = start.line;
        item.col = start.character;
        item.last_row = lsp::pos_to_lsp_pos(doc,max(item.start,item.end)).line;
    }
}

// An unnamed document cannot be opened again from its rows.
fn reopen_menu() -> bool {
    let same = buffer.path == last_context.path && active_scratch == last_context.scratch;
    let unchanged = same && buffer.editor_revision == last_context.editor_revision;
    if !last_context.located && !unchanged { return false; }
    dismiss();
    copy_menu(menu,last_menu);
    menu.revision += 1;
    if menu.dynamic_symbols { menu.version = buffer.version; }
    else if !same || unchanged { menu.version = -1; }
    true
}
