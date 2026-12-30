// Large goto, reference and symbol lists are projected onto the picker in
// bounded turns while the original packet is still pending. A provider in
// a multi-server request retains only its final rows and targets.
namespace svc;

import lsp.symbols;
import lsp.incoming;
import stdx.pool;

namespace req = lsp_request;

struct RowBatch {
    ticket: i64 = 0, provider: i64 = 0, id: i64 = 0, next: i64 = -1,
    ready: bool = false, overflow: bool = false,
}
struct RowStorage {
    items: svc_pool::Span = svc_pool::Span {},
    paths: svc_pool::Span = svc_pool::Span {},
    labels: svc_pool::Span = svc_pool::Span {},
}

var rows = RowBatch {};
var row_cursor = lsp::DiagnosticCursor {};
var row_parents: i64[>..] = [];
var row_items: Item[>..] = [];
var row_paths: u8[>..] = [];
var row_labels: u8[>..] = [];
var waiting_items = slice_pool<Item> {};
var waiting_paths = slice_pool<u8> {};
var waiting_labels = slice_pool<u8> {};

fn release_rows(entry: RowStorage&) {
    svc_pool::release(waiting_items, entry.items);
    svc_pool::release(waiting_paths, entry.paths);
    svc_pool::release(waiting_labels, entry.labels);
}

fn retain_rows(entry: RowStorage&) {
    let limit = unix::document_limit();
    if rows.overflow || !pooled::fits(waiting_items, row_items.len, limit / 128) ||
       !pooled::fits(waiting_paths, row_paths.len, limit) || !pooled::fits(waiting_labels, row_labels.len, limit) {
        status("Language server results exceed memory limit", event::Severity.Error);
        return;
    }
    svc_pool::replace(waiting_items, entry.items, row_items);
    svc_pool::replace(waiting_paths, entry.paths, row_paths);
    svc_pool::replace(waiting_labels, entry.labels, row_labels);
}

fn append_rows(items: const Item[:], paths: const u8[:], labels: const u8[:]) {
    if items.len == 0 { return; }
    let limit = unix::document_limit();
    if menu.items.len + items.len > limit / 128 || menu.data.len + paths.len > limit ||
       result.menu.len + labels.len + 1 > limit {
        status("Language server results exceed memory limit", event::Severity.Error);
        return;
    }
    let start = menu.items.len;
    if start > 0 { result.menu.push('\n'); }
    result.menu.append(labels);
    menu.items.append(items);
    let offset = menu.data.len;
    if offset > 0 {
        for &item in menu.items[start..] { item.a += offset; item.b += offset; }
    }
    menu.data.append(paths);
    result.preview = true;
    event::request_redraw(redraw);
}

fn append_rows(entry: RowStorage) {
    append_rows(svc_pool::view(waiting_items, entry.items), svc_pool::view(waiting_paths, entry.paths),
                svc_pool::view(waiting_labels, entry.labels));
}

fn push_row(c: Connection, location: lsp::Location, file: const u8[:], columns: const u8[:][:]) -> bool {
    let limit = unix::document_limit();
    var length = columns.len;
    for label in columns { length += label.len; }
    if row_items.len >= limit / 128 || row_paths.len + file.len > limit ||
       row_labels.len + length > limit { return false; }
    var item = location_item(c, location, file, row_cursor);
    item.a = row_paths.len;
    row_paths.append(file);
    item.b = row_paths.len;
    if row_items.len > 0 { row_labels.push('\n'); }
    for field, i in columns {
        if i > 0 { row_labels.push('\t'); }
        for ch in field { row_labels.push(if ch < 32 || ch == 127 { ' ' } else { ch }); }
    }
    row_items.push(item);
    true
}

fn project_row(c: Connection, node: json::Node?, symbols: bool, workspace: bool) -> bool {
    var file: u8[>..] = [];
    if !symbols {
        let loc = lsp::read_location(node);
        if !lsp::decode_uri(loc.uri, file) { return true; }
        var label: u8[>..] = [];
        format(label, path::relative(file, buffer.cwd), ":", loc.range.start.line + 1);
        return push_row(c, loc, file, [label[..]]);
    }
    let location .= json::member(node, "location");
    let loc = if location != null { lsp::read_location(location) }
              else { lsp::Location { buffer.uri[..], lsp::read_range(json::member(node, "selectionRange")) } };
    if !lsp::decode_uri(if workspace { loc.uri } else { buffer.uri[..] }, file) { return true; }
    let kind = lsp::symbol_kind(rpc::integer(node, "kind"));
    let name = rpc::string(node, "name");
    let container = rpc::string(node, "containerName");
    if workspace { return push_row(c, loc, file, [kind, name, container, path::relative(file, buffer.cwd)]); }
    push_row(c, loc, file, [kind, name, container])
}

fn project_rows(c: Connection, r: rpc::Request, array: i64, deadline_ns: i64) -> bool {
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let symbols = workspace || r.method == req::DocumentSymbolRequest;
    if !symbols && r.method != req::References && r.method != req::GotoDefinition &&
       r.method != req::GotoDeclaration && r.method != req::GotoImplementation &&
       r.method != req::GotoTypeDefinition { return true; }
    if workspace && !current_symbols(r.context) { return true; }
    if rows.ticket != c.wire.decode_ticket {
        row_items.clear();
        row_paths.clear();
        row_labels.clear();
        row_parents.clear();
        row_cursor.line = -1;
        row_cursor.marks.clear();
        rows = RowBatch { ticket: c.wire.decode_ticket, provider: c.client.id, id: r.id,
                          next: if incoming::nodes[array].first == null { -1 } else { array + 1 }, .. };
    }
    var count = 0;
    while rows.next >= 0 {
        let node .= incoming::node(rows.next);
        if !project_row(c, node, symbols, workspace) { rows.overflow = true; break; }
        let children = if symbols { incoming::member(rows.next, "children") } else { -1 };
        let next = incoming::following(rows.next);
        if children >= 0 && incoming::nodes[children].first != null {
            if next >= 0 { row_parents.push(next); }
            rows.next = children + 1;
        } else if next < 0 && row_parents.len > 0 { rows.next = row_parents.pop(); }
        else { rows.next = next; }
        count++;
        if count == 64 {
            if clock_ns() >= deadline_ns { return false; }
            count = 0;
        }
    }
    rows.ready = true;
    true
}

fn has_rows(c: Connection, r: rpc::Request) -> bool {
    rows.ready && rows.ticket == c.wire.decode_ticket && rows.provider == c.client.id && rows.id == r.id
}

fn display_rows(r: rpc::Request) {
    rows.ready = false;
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let symbols = workspace || r.method == req::DocumentSymbolRequest;
    if symbols { begin_symbols(workspace, workspace && r.context != 0); }
    else { begin_menu("Locations", buffer.version); }
    if rows.overflow { status("Language server results exceed memory limit", event::Severity.Error); }
    else { append_rows(row_items, row_paths, row_labels); }
    if symbols { finish_symbols(); }
    else { finish_locations(r.method); }
}
