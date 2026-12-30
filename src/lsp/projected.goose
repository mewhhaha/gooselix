// Large goto, reference and symbol lists are projected onto the picker in
// bounded turns while the original packet is still pending. A provider in
// a multi-server request retains only its final rows and targets.
namespace svc;

import lsp.position_cache;
import lsp.symbols;
import lsp.incoming;
import stdx.pool;

namespace req = lsp_request;

struct RowBatch {
    ticket: i64 = 0, provider: i64 = 0, id: i64 = 0, next: i64 = -1,
    ready: bool = false,
}
struct RowStorage {
    items: svc_pool::Span = svc_pool::Span {},
    paths: svc_pool::Span = svc_pool::Span {},
    labels: svc_pool::Span = svc_pool::Span {},
}

root struct ProjectedRows {
    items: Item[>..] = [], paths: u8[>..] = [], labels: u8[>..] = [],
    overflow: bool = false,
}

var rows = RowBatch {};
var row_parents: i64[>..] = [];
var staged_rows = ProjectedRows {};
var row_cursor = lsp::PositionCursor {};
var waiting_items = slice_pool<Item> {};
var waiting_paths = slice_pool<u8> {};
var waiting_labels = slice_pool<u8> {};

fn release_rows(entry: RowStorage&) {
    svc_pool::release(waiting_items, entry.items);
    svc_pool::release(waiting_paths, entry.paths);
    svc_pool::release(waiting_labels, entry.labels);
}

fn retain_rows(entry: RowStorage&, projected: const ProjectedRows&) {
    let limit = unix::document_limit();
    if projected.overflow || !pooled::fits(waiting_items, projected.items.len, limit / 128) ||
       !pooled::fits(waiting_paths, projected.paths.len, limit) || !pooled::fits(waiting_labels, projected.labels.len, limit) {
        status("Language server results exceed memory limit", event::Severity.Error);
        return;
    }
    svc_pool::replace(waiting_items, entry.items, projected.items);
    svc_pool::replace(waiting_paths, entry.paths, projected.paths);
    svc_pool::replace(waiting_labels, entry.labels, projected.labels);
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

fn push_row(projected: ProjectedRows&, cursor: lsp::PositionCursor&, c: Connection,
            location: lsp::Location, file: const u8[:], columns: const u8[:][:]) -> bool {
    let limit = unix::document_limit();
    var length = columns.len;
    for label in columns { length += label.len; }
    if projected.items.len >= limit / 128 || projected.paths.len + file.len > limit ||
       projected.labels.len + length > limit { return false; }
    var item = location_item(c, location, file, cursor);
    item.a = projected.paths.len;
    projected.paths.append(file);
    item.b = projected.paths.len;
    if projected.items.len > 0 { projected.labels.push('\n'); }
    for field, i in columns {
        if i > 0 { projected.labels.push('\t'); }
        for ch in field { projected.labels.push(if ch < 32 || ch == 127 { ' ' } else { ch }); }
    }
    projected.items.push(item);
    true
}

fn project_row(projected: ProjectedRows&, cursor: lsp::PositionCursor&, c: Connection,
               node: json::Node?, symbols: bool, workspace: bool) -> bool {
    var file: u8[>..] = [];
    if !symbols {
        let loc = lsp::read_location(node);
        if !lsp::decode_uri(loc.uri, file) { return true; }
        var label: u8[>..] = [];
        format(label, path::relative(file, buffer.cwd), ":", loc.range.start.line + 1);
        return push_row(projected, cursor, c, loc, file, [label[..]]);
    }
    let name, kind, container, loc = lsp::read_symbol(node, buffer.uri);
    if !lsp::decode_uri(if workspace { loc.uri } else { buffer.uri[..] }, file) { return true; }
    if workspace {
        return push_row(projected, cursor, c, loc, file, [kind, name, container, path::relative(file, buffer.cwd)]);
    }
    push_row(projected, cursor, c, loc, file, [kind, name, container])
}

// A short answer can arrive on another connection between polls of a
// large frame. Build its rows in a separate arena and release it at once.
fn collect_rows(c: Connection, r: rpc::Request, value: json::Node?, storage: RowStorage&) {
    if has_rows(c, r) {
        rows.ready = false;
        retain_rows(storage, staged_rows);
        return;
    }
    var projected = ProjectedRows {};
    var cursor = lsp::PositionCursor {};
    let workspace = r.method == req::WorkspaceSymbolRequest;
    if workspace || r.method == req::DocumentSymbolRequest {
        lsp::each_symbol_node(value) { node =>
            if !projected.overflow && !project_row(projected, cursor, c, node, true, workspace) { projected.overflow = true; }
        };
    } else {
        let list = rpc::array(value);
        var node .= if list { rpc::first(value) } else { value };
        while node {
            if !project_row(projected, cursor, c, node, false, false) { projected.overflow = true; break; }
            if !list { break; }
            node .= node.next;
        }
    }
    retain_rows(storage, projected);
}

fn project_rows(c: Connection, r: rpc::Request, array: i64, deadline_ns: i64) -> bool {
    let projected .= staged_rows;
    let cursor .= row_cursor;
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let symbols = workspace || r.method == req::DocumentSymbolRequest;
    if !symbols && r.method != req::References && r.method != req::GotoDefinition &&
       r.method != req::GotoDeclaration && r.method != req::GotoImplementation &&
       r.method != req::GotoTypeDefinition { return true; }
    if workspace && !current_symbols(r.context) { return true; }
    if rows.ticket != c.wire.decode_ticket {
        projected.overflow = false;
        projected.items.clear();
        projected.paths.clear();
        projected.labels.clear();
        row_parents.clear();
        lsp::reset_positions(cursor);
        rows = RowBatch { ticket: c.wire.decode_ticket, provider: c.client.id, id: r.id,
                          next: if incoming::nodes[array].first == null { -1 } else { array + 1 }, .. };
    }
    var count = 0;
    while rows.next >= 0 {
        let node .= incoming::node(rows.next);
        if !project_row(projected, cursor, c, node, symbols, workspace) { projected.overflow = true; break; }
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
    let projected .= staged_rows;
    rows.ready = false;
    let workspace = r.method == req::WorkspaceSymbolRequest;
    let symbols = workspace || r.method == req::DocumentSymbolRequest;
    if symbols { begin_symbols(workspace, workspace && r.context != 0); }
    else { begin_menu("Locations", buffer.version); }
    if projected.overflow { status("Language server results exceed memory limit", event::Severity.Error); }
    else { append_rows(projected.items, projected.paths, projected.labels); }
    if symbols { finish_symbols(); }
    else { finish_locations(r.method); }
}
