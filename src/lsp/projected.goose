// Large goto, reference and symbol lists are projected onto the picker in
// bounded turns while the original packet is still pending. A provider in
// a multi-server request retains only its final rows and targets.
namespace svc;

import lsp.symbols;
import lsp_types.responses;
import lsp.incoming;
import stdx.pool;


struct RowBatch {
    ticket: i64 = 0, provider: i64 = 0, id: i64 = 0, next: i64 = -1,
    ready: bool = false, form: lsp::Listing = lsp::Listing.Locations,
}
struct RowStorage {
    items: svc_pool::Span = svc_pool::Span {},
    paths: svc_pool::Span = svc_pool::Span {},
    labels: svc_pool::Span = svc_pool::Span {},
}

root struct ProjectedRows {
    items: Item[>..] = [], paths: u8[>..] = [], labels: u8[>..] = [],
    overflow: bool = false, malformed: bool = false,
}

// The files of the document symbol requests that are still running. An
// answer belongs to the file it was asked for even when another one has the
// focus by then. The context of a request is the offset of its file here.
var outlined: u8[>..] = [];
root struct StagedRows {
    batch: RowBatch = RowBatch {},
    parents: i64[>..] = [],
}
var staged_answer = StagedRows {};
var staged_rows = ProjectedRows {};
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
    if projected.malformed { return; }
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

fn push_row(projected: ProjectedRows&, c: Connection, location: lsp::Location,
            file: const u8[:], columns: const u8[:][:]) -> bool {
    let limit = unix::document_limit();
    var length = columns.len;
    for label in columns { length += label.len; }
    if projected.items.len >= limit / 128 || projected.paths.len + file.len > limit ||
       projected.labels.len + length > limit { return false; }
    var item = location_item(c, location);
    let last = if projected.items.len > 0 { projected.items[projected.items.len-1] } else { Item {} };
    if projected.paths[last.a..last.b] == file { item.a = last.a; item.b = last.b; }
    else {
        item.a = projected.paths.len;
        projected.paths.append(file);
        item.b = projected.paths.len;
    }
    if projected.items.len > 0 { projected.labels.push('\n'); }
    for field, i in columns {
        if i > 0 { projected.labels.push('\t'); }
        write_cell(projected.labels, field);
    }
    projected.items.push(item);
    true
}

fn remember_outline(uri: const u8[:]) -> i64 {
    if !awaiting(lsp::Method.DocumentSymbol) { outlined.clear(); }
    let at = outlined.len;
    format(outlined, uri, "\x00");
    at
}

fn outline_file(r: rpc::Request) -> const u8[:] {
    if r.method != lsp::Method.DocumentSymbol || r.subject >= outlined.len { return ""; }
    let uri, _, _ = split_once(outlined[r.subject..], 0);
    uri
}

fn project_row(projected: ProjectedRows&, c: Connection, form: lsp::Listing, outline: const u8[:], node: json::WireNode?) -> bool {
    if !lsp::listed(form, node) { projected.malformed = true; return false; }
    var file: u8[>..] = [];
    if form == lsp::Listing.Locations || form == lsp::Listing.Links {
        let loc = lsp::read_location(node);
        if !lsp::decode_uri(loc.uri, file) { return true; }
        var label: u8[>..] = [];
        format(label, path::relative(file, buffer.cwd), ":", loc.range.start.line + 1);
        return push_row(projected, c, loc, file, [label[..]]);
    }
    let workspace = outline.len == 0;
    let name, kind, container, loc = lsp::read_symbol(node, outline);
    if !lsp::decode_uri(if workspace { loc.uri } else { outline }, file) { return true; }
    if workspace {
        return push_row(projected, c, loc, file, [kind, name, container, path::relative(file, buffer.cwd)]);
    }
    push_row(projected, c, loc, file, [kind, name, container])
}

// A short answer can arrive on another connection between polls of a
// large frame, so its rows need an arena of their own.
fn build_rows(projected: ProjectedRows&, c: Connection, r: rpc::Request, value: json::WireNode?) {
    let single = rpc::object(value) && locates(r.method) && r.method != lsp::Method.References;
    let head .= if single { value } else { rpc::first(value) };
    let form = lsp::listing(r.method, head);
    let outline = outline_file(r);
    if single {
        if form == lsp::Listing.Links || !project_row(projected, c, form, outline, head) { projected.malformed = true; }
        return;
    }
    if rpc::nonnull(value) && !rpc::array(value) { projected.malformed = true; return; }
    var parents: json::WireNode?[>..<] = [];
    var node .= head;
    while node {
        if !project_row(projected, c, form, outline, node) {
            projected.overflow = !projected.malformed;
            return;
        }
        let child .= if form == lsp::Listing.Outline { rpc::first(json::member(node, "children")) } else { null };
        if child {
            parents.push(node.next);
            node .= child;
        } else {
            node .= node.next;
            while node == null && parents.len > 0 { node .= parents.pop(); }
        }
    }
}

fn collect_rows(c: Connection, r: rpc::Request, value: json::WireNode?, storage: RowStorage&) {
    if has_rows(c, r) {
        staged_answer.batch.ready = false;
        retain_rows(storage, staged_rows);
        return;
    }
    var projected = ProjectedRows {};
    build_rows(projected, c, r, value);
    retain_rows(storage, projected);
}

fn project_rows(c: Connection, r: rpc::Request, array: i64, deadline_ns: i64) -> bool {
    let projected .= staged_rows;
    let workspace = r.method == lsp::Method.WorkspaceSymbol;
    let symbols = workspace || r.method == lsp::Method.DocumentSymbol;
    if !symbols && !locates(r.method) { return true; }
    if workspace && !current_symbols(r) { return true; }
    if staged_answer.batch.ticket != c.wire.decode_ticket {
        projected.overflow = false;
        projected.malformed = false;
        projected.items.clear();
        projected.paths.clear();
        projected.labels.clear();
        staged_answer.parents.clear();
        let head = incoming::first(array);
        staged_answer.batch = RowBatch { ticket: c.wire.decode_ticket, provider: c.client.id, id: r.id, next: head,
                          form: if head >= 0 { lsp::listing(r.method, incoming::node(head)) } else { lsp::Listing.Locations }, .. };
    }
    var count = 0;
    while staged_answer.batch.next >= 0 {
        let node .= incoming::node(staged_answer.batch.next);
        if !project_row(projected, c, staged_answer.batch.form, outline_file(r), node) {
            projected.overflow = !projected.malformed;
            break;
        }
        let children = if staged_answer.batch.form == lsp::Listing.Outline { incoming::member(staged_answer.batch.next, "children") } else { -1 };
        let next = incoming::following(staged_answer.batch.next);
        let child = incoming::first(children);
        if child >= 0 {
            if next >= 0 { staged_answer.parents.push(next); }
            staged_answer.batch.next = child;
        } else if next < 0 && staged_answer.parents.len > 0 { staged_answer.batch.next = staged_answer.parents.pop(); }
        else { staged_answer.batch.next = next; }
        count++;
        if count == 64 {
            if clock_ns() >= deadline_ns { return false; }
            count = 0;
        }
    }
    staged_answer.batch.ready = true;
    true
}

fn has_rows(c: Connection, r: rpc::Request) -> bool {
    let batch = staged_answer.batch;
    batch.ready && batch.ticket == c.wire.decode_ticket && batch.provider == c.client.id && batch.id == r.id
}

fn display_rows(r: rpc::Request) {
    staged_answer.batch.ready = false;
    show_rows(r, staged_rows);
}

fn show_rows(r: rpc::Request, projected: const ProjectedRows&) {
    let workspace = r.method == lsp::Method.WorkspaceSymbol;
    let symbols = workspace || r.method == lsp::Method.DocumentSymbol;
    if symbols { begin_symbols(workspace, r.purpose == rpc::Purpose.Query); }
    else { begin_menu(pick::Table.Locations, buffer.version); }
    if projected.overflow { status("Language server results exceed memory limit", event::Severity.Error); }
    else if !projected.malformed { append_rows(projected.items, projected.paths, projected.labels); }
    if symbols { finish_symbols(); }
    else { finish_locations(r.method); }
}

// Goto, references and symbols from a single small response.
fn receive_rows(c: Connection, r: rpc::Request, value: json::WireNode?) {
    if r.method == lsp::Method.WorkspaceSymbol && !current_symbols(r) { return; }
    var projected = ProjectedRows {};
    build_rows(projected, c, r, value);
    show_rows(r, projected);
}
