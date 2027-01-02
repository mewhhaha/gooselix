// helix-term/src/handlers/document_links.rs and helix-view/src/document.rs.
// A provider's positions belong to a document. Keep them mapped across edits
// until its next response and retain them while a different split has focus.
namespace svc;

import lsp.document_requests;
import core.transaction;
import lsp.position_cache;

struct DocumentLink {
    provider: i64, document: i64, start: i64, end: i64,
    a: i64, b: i64, resolved: bool,
}
root struct LinkCache {
    rows: DocumentLink[>..] = [],
    data: u8[>..] = [],
    order: i64[>..] = [],
    dirty: bool = false,
}
var link_cache = LinkCache {};

fn clear_links(provider: i64 = -1, document: i64 = -1) {
    var count = 0;
    var size = 0;
    for i in link_cache.rows.len {
        var item = link_cache.rows[i];
        if (provider < 0 || item.provider == provider) && (document < 0 || item.document == document) {
            link_cache.dirty = true;
            continue;
        }
        let length = item.b - item.a;
        if item.a > size { link_cache.data[size..size + length].move_from(link_cache.data[item.a..item.b]); }
        item.a = size;
        size += length;
        item.b = size;
        link_cache.rows[count] = item;
        count++;
    }
    link_cache.rows.pop_n(link_cache.rows.len - count);
    link_cache.data.resize(size, 0);
}

// A secondary index preserves insertion order for compaction and stable ties.
fn ordered_links(document: i64) -> const i64[:] {
    if link_cache.dirty {
        link_cache.order.clear();
        fn before(i: i64, j: i64) -> bool {
            let a = link_cache.rows[i];
            let b = link_cache.rows[j];
            if a.document != b.document { return a.document < b.document; }
            if a.start != b.start { return a.start < b.start; }
            a.end < b.end || (a.end == b.end && i < j)
        }
        var ordered = true;
        for i in link_cache.rows.len {
            if ordered && i > 0 && before(i, i - 1) { ordered = false; }
            link_cache.order.push(i);
        }
        if !ordered { sort(link_cache.order) { i, j => before(i, j) }; }
        link_cache.dirty = false;
    }
    var a = 0;
    var b = link_cache.order.len;
    while a < b {
        let p = (a + b) / 2;
        if link_cache.rows[link_cache.order[p]].document < document { a = p + 1; }
        else { b = p; }
    }
    while b < link_cache.order.len && link_cache.rows[link_cache.order[b]].document == document { b++; }
    link_cache.order[a..b]
}

fn document_link_ranges(index: i64, out: hx::Range[>..]&) {
    out.clear();
    if index < 0 { return; }
    for i in ordered_links(index) {
        let link = link_cache.rows[i];
        if link.start >= link.end { continue; }
        if out.len > 0 && out[out.len - 1].head >= link.start {
            out[out.len - 1].head = max(out[out.len - 1].head, link.end);
        } else { out.push(hx::range(link.start, link.end)); }
    }
}

fn map_links(index: i64, old: const u8[:], transaction: const hx::Transaction&) {
    var mapping = hx::Mapping {};
    var changed = false;
    for i in ordered_links(index) {
        let item .= link_cache.rows[i];
        item.start = hx::map_endpoint(old, transaction, mapping, item.start, hx::Assoc.After);
        var right = mapping;
        item.end = hx::map_endpoint(old, transaction, right, item.end, hx::Assoc.After);
        changed = true;
    }
    if changed { link_cache.dirty = true; }
}

fn append_link(doc: lsp::Document, link: json::WireNode?, server: i64, index: i64, cursor: lsp::PositionCursor&,
               out: DocumentLink[>..]&, data: u8[>..]&, raw: const u8[:] = "") {
    // Unlike other ranges, one that ends before its start is ignored.
    let range = lsp::read_range(json::member(link, "range"));
    let start = lsp::cached_position(doc, range.start, cursor);
    let end = lsp::cached_position(doc, range.end, cursor);
    let target = rpc::string(link, "target");
    if start < 0 || end < start || find(target, "\x00") >= 0 { return; }
    let at = data.len;
    if target.len > 0 { data.append(target); }
    else if raw.len > 0 { data.append(raw); }
    else { rpc::value(data, link); }
    out.push(DocumentLink { server, index, start, end, at, data.len, target.len > 0 });
}

fn cache_links(index: i64, server: i64, fresh: const DocumentLink[:], data: const u8[:]) {
    let limit = unix::document_limit();
    if link_cache.rows.len + fresh.len > limit / 56 || link_cache.data.len + data.len > limit {
        var count = 0;
        var bytes = 0;
        for item in link_cache.rows {
            if item.document == index && item.provider == server { continue; }
            count++;
            bytes += item.b - item.a;
        }
        if count + fresh.len > limit / 56 || bytes + data.len > limit { return; }
    }
    clear_links(server, index);
    for link in fresh {
        var item = link;
        item.a = link_cache.data.len;
        link_cache.data.append(data[link.a..link.b]);
        item.b = link_cache.data.len;
        link_cache.rows.push(item);
    }
    if fresh.len > 0 { link_cache.dirty = true; }
    event::request_redraw(redraw);
}
