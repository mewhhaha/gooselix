// helix-term/src/ui/lsp/hover.rs. A hover popup owns its results even if
// a language server shuts down or the response arena is reused.
namespace svc;

import lsp.result;
import platform.linux;
import lsp_types.hover;

struct HoverPage { start: i64, body: i64, end: i64 }

var hover_data: u8[>..] = [];
var hover_pages: HoverPage[>..] = [];
var hover_selected = -1;
var hover_version = -1;

fn begin_hover() {
    hover_data.clear();
    hover_pages.clear();
    hover_selected = -1;
    hover_version = buffer.version;
}

fn append_hover(name: const u8[:], value: json::WireNode?) {
    if !rpc::nonnull(json::member(value, "contents")) { return; }
    var body: u8[>..] = [];
    lsp::hover(value, body);
    append_hover_page(name, body);
}

fn append_hover_page(name: const u8[:], body: const u8[:]) {
    if hover_data.len + name.len + body.len > unix::document_limit() {
        status("Hover documentation exceeds memory limit", event::Severity.Error);
        return;
    }
    let a = hover_data.len;
    hover_data.append(name);
    let b = hover_data.len;
    hover_data.append(body);
    hover_pages.push(HoverPage { a, b, hover_data.len });
}

fn hover_index() -> i64, i64 { return hover_selected, hover_pages.len; }

fn hover_server() -> const u8[:] {
    if hover_selected < 0 { return ""; }
    let page = hover_pages[hover_selected];
    return hover_data[page.start..page.body];
}

fn show_hover(index: i64) {
    if hover_pages.len == 0 { status("No hover results available."); return; }
    hover_selected = index;
    let page = hover_pages[index];
    // Helix opens a popup for an empty text as well.
    show(tui::PopupKind.Hover, if page.end > page.body { hover_data[page.body..page.end] } else { " " });
}

fn move_hover(delta: i64) -> bool {
    if hover_version != buffer.version || hover_selected < 0 || busy() { return false; }
    let count = hover_pages.len;
    show_hover((hover_selected + delta % count + count) % count);
    true
}
