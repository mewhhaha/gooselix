// helix-term/src/ui/lsp/hover.rs. A hover popup owns its results even if
// a language server shuts down or the response arena is reused.
namespace svc;

import lsp.result;
import platform.linux;
import lsp_types.hover;

struct HoverPage { start: i64, body: i64, end: i64 }

root struct Hover {
    data: u8[>..] = [],
    pages: HoverPage[>..] = [],
    selected: i64 = -1,
    version: i64 = -1,
}
var hover = Hover {};

fn begin_hover() {
    hover.data.clear();
    hover.pages.clear();
    hover.selected = -1;
    hover.version = buffer.version;
}

fn append_hover(name: const u8[:], value: json::WireNode?) {
    if !rpc::nonnull(json::member(value, "contents")) { return; }
    var body: u8[>..] = [];
    lsp::hover(value, body);
    append_hover_page(name, body);
}

fn append_hover_page(name: const u8[:], body: const u8[:]) {
    if hover.data.len + name.len + body.len > unix::document_limit() {
        status("Hover documentation exceeds memory limit", event::Severity.Error);
        return;
    }
    let a = hover.data.len;
    hover.data.append(name);
    let b = hover.data.len;
    hover.data.append(body);
    hover.pages.push(HoverPage { a, b, hover.data.len });
}

fn hover_index() -> i64, i64 { return hover.selected, hover.pages.len; }

fn hover_server() -> const u8[:] {
    if hover.selected < 0 { return ""; }
    let page = hover.pages[hover.selected];
    return hover.data[page.start..page.body];
}

fn show_hover(index: i64) {
    if hover.pages.len == 0 { status("No hover results available."); return; }
    hover.selected = index;
    let page = hover.pages[index];
    // Helix opens a popup for an empty text as well.
    show(tui::PopupKind.Hover, if page.end > page.body { hover.data[page.body..page.end] } else { " " });
}

fn move_hover(delta: i64) -> bool {
    if hover.version != buffer.version || hover.selected < 0 || busy() { return false; }
    let count = hover.pages.len;
    show_hover((hover.selected + delta % count + count) % count);
    true
}
