// Colors, links, highlights and inlay hints belong to the requested
// document even after it loses focus. Project long lists in bounded steps,
// then publish the whole provider at once. Check pending IDs and versions
// again at dispatch because a view can move or disappear between steps.
namespace svc;

import lsp.inlay_hints;
import lsp.incoming;
import stdx.order;


struct AnnotationTarget {
    index: i64 = -1, priority: i64 = 0, window: i64 = -1,
}

fn annotation_request(method: lsp::Method) -> bool {
    match method { DocumentColor => true, DocumentLink => true, InlayHint => true, DocumentHighlight => true, _ => false }
}

fn highlight_target(client: const lsp::Client&, r: rpc::Request, consume: bool) -> AnnotationTarget {
    if r.purpose == rpc::Purpose.Command {
        if stale_request(r) { return AnnotationTarget {}; }
        return AnnotationTarget { index: foreground, .. };
    }
    if !preferences.highlights || r.target < 0 || pull_slot(r.target, client.id) < 0 { return AnnotationTarget {}; }
    let index = highlight_window(r.target, r.subject);
    if index < 0 { return AnnotationTarget {}; }
    let win .= highlight_windows[index];
    if win.pending != r.id || win.provider != client.id { return AnnotationTarget {}; }
    if consume { win.pending = 0; }
    if win.version != r.version || documents[r.target].version != r.version { return AnnotationTarget {}; }
    AnnotationTarget { index: r.target, window: index, .. }
}

fn publish_highlights(window: i64, ranges: hx::Range[:]) {
    if window >= 0 { store_highlights(window, ranges); }
    else {
        // Explicit selection follows the current primary cursor, which
        // may have moved during the request. Preserve the server order.
        for r in ranges {
            if viewpoint.cursor >= r.anchor && viewpoint.cursor < r.head { result.primary = result.selections.len; }
            result.selections.push(r);
        }
    }
    event::request_redraw(redraw);
}

fn annotation_target(client: const lsp::Client&, r: rpc::Request, consume: bool, failed: bool = false) -> AnnotationTarget {
    if r.id <= 0 { return AnnotationTarget {}; }
    if r.method == lsp::Method.DocumentHighlight { return highlight_target(client, r, consume); }
    if r.method == lsp::Method.InlayHint {
        if !preferences.inlay_hints { return AnnotationTarget {}; }
        for win, i in inlay_windows {
            if win.view != r.subject || win.provider != client.id || win.pending != r.id { continue; }
            if consume { inlay_windows[i].pending = 0; }
            if pull_slot(win.document, client.id) < 0 || documents[win.document].version != r.version ||
               win.limit != preferences.inlay_limit || !covers(win, win.requested_first, win.requested_last) {
                return AnnotationTarget {};
            }
            if consume && !failed {
                inlay_windows[i].first = win.requested_first;
                inlay_windows[i].last = win.requested_last;
            }
            if consume { inlay_windows[i].failed = failed; }
            return AnnotationTarget { index: win.document, window: i, .. };
        }
        return AnnotationTarget {};
    }
    let index = r.subject;
    let slot = pull_slot(index, client.id);
    if slot < 0 || documents[index].version != r.version { return AnnotationTarget {}; }
    let info .= providers(documents[index])[slot];
    if r.method == lsp::Method.DocumentColor {
        if !preferences.colors || info.details.colors != r.id { return AnnotationTarget {}; }
        if consume { info.details.colors = 0; }
    } else {
        if info.details.links != r.id { return AnnotationTarget {}; }
        if consume { info.details.links = 0; }
    }
    AnnotationTarget { index: index, priority: info.priority, .. }
}

struct AnnotationBatch {
    ticket: i64 = 0, provider: i64 = 0, id: i64 = 0, next: i64 = -1,
    ordinal: i64 = 0, ready: bool = false, malformed: bool = false,
}
root struct StagedAnnotations {
    batch: AnnotationBatch = AnnotationBatch {},
    starts: i64[>..] = [],
    highlights: hx::Range[>..] = [],
    colors: lsp::DocumentColor[>..] = [],
    links: DocumentLink[>..] = [],
    targets: u8[>..] = [],
}
var staged_notes = StagedAnnotations {};
var annotation_cursor = lsp::PositionCursor {};
var annotation_order = ordering::Order {};
var staged_hints = lsp::Inlays {};

fn annotation_document(index: i64, encoding: lsp::OffsetEncoding) -> lsp::Document {
    if index == foreground { return lsp::Document { snapshot_text(), snapshot_rows(), encoding }; }
    let text = stored(documents[index].text);
    if staged_notes.starts.len == 0 { lsp::index_document(text, staged_notes.starts); }
    lsp::Document { text, staged_notes.starts, encoding }
}

fn prepare_annotations(c: Connection, r: rpc::Request, array: i64, payload: const u8[:], deadline_ns: i64) -> bool {
    let target = annotation_target(c.client, r, false);
    if target.index < 0 { return true; }
    if staged_notes.batch.ticket != c.wire.decode_ticket {
        staged_notes.batch = AnnotationBatch {
            ticket: c.wire.decode_ticket, provider: c.client.id, id: r.id,
            next: incoming::first(array), ..
        };
        lsp::reset_positions(annotation_cursor);
        ordering::reset(annotation_order);
        staged_notes.starts.clear();
        staged_notes.colors.clear();
        staged_notes.highlights.clear();
        staged_notes.links.clear();
        staged_notes.targets.clear();
        staged_hints.items.clear();
        staged_hints.labels.clear();
    }
    let doc = annotation_document(target.index, c.client.encoding);
    while staged_notes.batch.next >= 0 {
        let item .= incoming::node(staged_notes.batch.next);
        if !lsp::annotation(r.method, item) {
            staged_notes.batch.malformed = true;
            staged_notes.batch.ready = true;
            return true;
        }
        match r.method {
            DocumentHighlight => {
                append_highlight(doc, item, annotation_cursor, target.window >= 0, staged_notes.highlights);
            },
            DocumentColor => {
                lsp::append_color(doc, item, c.client.id, target.index, target.priority, staged_notes.colors.len,
                                  annotation_cursor, staged_notes.colors);
            },
            InlayHint => {
                lsp::append_inlay(doc, item, c.client.id, staged_hints, preferences.inlay_limit, annotation_cursor);
            },
            _ => {
                let raw = incoming::array_item(payload, staged_notes.batch.ordinal);
                append_link(doc, item, c.client.id, target.index, annotation_cursor,
                            staged_notes.links, staged_notes.targets, raw);
            },
        }
        staged_notes.batch.next = incoming::following(staged_notes.batch.next);
        staged_notes.batch.ordinal++;
        if (staged_notes.batch.ordinal & 63) == 0 && clock_ns() >= deadline_ns { return false; }
    }
    staged_notes.batch.ready = match r.method {
        DocumentHighlight => target.window < 0 ||
            ordering::stable_until(staged_notes.highlights, annotation_order, deadline_ns) { a, b => before_highlight(a, b) },
        DocumentColor => ordering::stable_until(staged_notes.colors, annotation_order, deadline_ns) { a, b =>
            lsp::before_color(a, b)
        },
        InlayHint => ordering::stable_until(staged_hints.items, annotation_order, deadline_ns) { a, b =>
            a.original < b.original
        },
        _ => ordering::stable_until(staged_notes.links, annotation_order, deadline_ns) { a, b =>
            a.start < b.start || (a.start == b.start && a.end < b.end)
        },
    };
    staged_notes.batch.ready
}

fn prepared_annotations(c: Connection, r: rpc::Request) -> bool {
    staged_notes.batch.ready && staged_notes.batch.ticket == c.wire.decode_ticket &&
    staged_notes.batch.provider == c.client.id && staged_notes.batch.id == r.id
}

// Small packets on another connection can arrive during an unfinished
// projection. Their temporary rows must be independent of that scratch.
fn receive_annotations(c: Connection, r: rpc::Request, value: json::WireNode?, failed: bool = false) {
    let target = annotation_target(c.client, r, true, failed);
    // Colors and links are replaced even if a server fails. Highlights and
    // hints keep their old ranges.
    let kept = r.method == lsp::Method.DocumentHighlight || r.method == lsp::Method.InlayHint;
    if target.index < 0 || (failed && kept) { return; }
    let provider = c.client.id;
    if !failed && prepared_annotations(c, r) {
        staged_notes.batch.ready = false;
        match r.method {
            DocumentHighlight => { publish_highlights(target.window, staged_notes.highlights); },
            DocumentColor => { cache_colors(target.index, provider, staged_notes.colors); },
            InlayHint => { cache_inlays(inlay_windows[target.window], staged_hints, true); },
            _ => { cache_links(target.index, provider, staged_notes.links, staged_notes.targets); },
        }
        return;
    }
    var starts: i64[>..] = [];
    let doc = document_snapshot(target.index, c.client.encoding, starts);
    match r.method {
        DocumentHighlight => {
            var ranges: hx::Range[>..] = [];
            var cursor = lsp::PositionCursor {};
            var item .= rpc::first(value);
            while item {
                append_highlight(doc, item, cursor, target.window >= 0, ranges);
                item .= item.next;
            }
            if target.window >= 0 { sort(ranges) { a, b => before_highlight(a, b) }; }
            publish_highlights(target.window, ranges);
        },
        DocumentColor => {
            var fresh: lsp::DocumentColor[>..] = [];
            lsp::document_colors(doc, value, provider, fresh, target.index, target.priority);
            cache_colors(target.index, provider, fresh);
        },
        InlayHint => {
            var parsed = lsp::Inlays {};
            lsp::append_inlay_hints(doc, value, provider, parsed, preferences.inlay_limit);
            cache_inlays(inlay_windows[target.window], parsed);
        },
        _ => {
            var rows: DocumentLink[>..] = [];
            var data: u8[>..] = [];
            var cursor = lsp::PositionCursor {};
            var item .= rpc::first(value);
            while item {
                append_link(doc, item, provider, target.index, cursor, rows, data);
                item .= item.next;
            }
            cache_links(target.index, provider, rows, data);
        },
    }
}
