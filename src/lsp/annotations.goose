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
    method == lsp::Method.DocumentColor || method == lsp::Method.DocumentLink ||
    method == lsp::Method.InlayHint || method == lsp::Method.DocumentHighlight
}

fn highlight_target(client: const lsp::Client&, r: rpc::Request, consume: bool) -> AnnotationTarget {
    if r.purpose == rpc::Purpose.Command {
        if stale_request(r) { return AnnotationTarget {}; }
        return AnnotationTarget { index: foreground, .. };
    }
    if !auto_highlight || r.target < 0 || pull_slot(r.target, client.id) < 0 { return AnnotationTarget {}; }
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
            if focus_cursor >= r.anchor && focus_cursor < r.head { result.primary = result.selections.len; }
            result.selections.push(r);
        }
    }
    event::request_redraw(redraw);
}

fn annotation_target(client: const lsp::Client&, r: rpc::Request, consume: bool, failed: bool = false) -> AnnotationTarget {
    if r.id <= 0 { return AnnotationTarget {}; }
    if r.method == lsp::Method.DocumentHighlight { return highlight_target(client, r, consume); }
    if r.method == lsp::Method.InlayHint {
        if !inlay_hints { return AnnotationTarget {}; }
        for win, i in inlay_windows {
            if win.view != r.subject || win.provider != client.id || win.pending != r.id { continue; }
            if consume { inlay_windows[i].pending = 0; }
            if pull_slot(win.document, client.id) < 0 || documents[win.document].version != r.version ||
               win.limit != inlay_limit || !covers(win, win.requested_first, win.requested_last) {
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
        if !show_colors || info.details.colors != r.id { return AnnotationTarget {}; }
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
var annotations = AnnotationBatch {};
var annotation_cursor = lsp::PositionCursor {};
var annotation_starts: i64[>..] = [];
var annotation_order = ordering::Order {};
var staged_highlights: hx::Range[>..] = [];
var staged_colors: lsp::DocumentColor[>..] = [];
var staged_links: DocumentLink[>..] = [];
var staged_targets: u8[>..] = [];
var staged_hints = lsp::Inlays {};

fn annotation_document(index: i64, encoding: lsp::OffsetEncoding) -> lsp::Document {
    if index == foreground { return lsp::Document { snapshot_text(), snapshot_rows(), encoding }; }
    let text = stored(documents[index].text);
    if annotation_starts.len == 0 { lsp::index_document(text, annotation_starts); }
    lsp::Document { text, annotation_starts, encoding }
}

fn prepare_annotations(c: Connection, r: rpc::Request, array: i64, payload: const u8[:], deadline_ns: i64) -> bool {
    let target = annotation_target(c.client, r, false);
    if target.index < 0 { return true; }
    if annotations.ticket != c.wire.decode_ticket {
        annotations = AnnotationBatch {
            ticket: c.wire.decode_ticket, provider: c.client.id, id: r.id,
            next: incoming::first(array), ..
        };
        lsp::reset_positions(annotation_cursor);
        ordering::reset(annotation_order);
        annotation_starts.clear();
        staged_colors.clear();
        staged_highlights.clear();
        staged_links.clear();
        staged_targets.clear();
        staged_hints.items.clear();
        staged_hints.labels.clear();
    }
    let highlight = r.method == lsp::Method.DocumentHighlight;
    let color = r.method == lsp::Method.DocumentColor;
    let inlay = r.method == lsp::Method.InlayHint;
    let doc = annotation_document(target.index, c.client.encoding);
    while annotations.next >= 0 {
        let item .= incoming::node(annotations.next);
        if !lsp::annotation(r.method, item) {
            annotations.malformed = true;
            annotations.ready = true;
            return true;
        }
        if highlight {
            append_highlight(doc, item, annotation_cursor, target.window >= 0, staged_highlights);
        } else if color {
            lsp::append_color(doc, item, c.client.id, target.index, target.priority, staged_colors.len,
                              annotation_cursor, staged_colors);
        } else if inlay {
            lsp::append_inlay(doc, item, c.client.id, staged_hints, inlay_limit, annotation_cursor);
        } else {
            let raw = incoming::array_item(payload, annotations.ordinal);
            append_link(doc, item, c.client.id, target.index, annotation_cursor, staged_links, staged_targets, raw);
        }
        annotations.next = incoming::following(annotations.next);
        annotations.ordinal++;
        if (annotations.ordinal & 63) == 0 && clock_ns() >= deadline_ns { return false; }
    }
    if highlight {
        if target.window < 0 { annotations.ready = true; }
        else {
            annotations.ready = ordering::stable_until(staged_highlights, annotation_order, deadline_ns) { a, b =>
                before_highlight(a, b)
            };
        }
    } else if color {
        annotations.ready = ordering::stable_until(staged_colors, annotation_order, deadline_ns) { a, b =>
            lsp::before_color(a, b)
        };
    } else if inlay {
        annotations.ready = ordering::stable_until(staged_hints.items, annotation_order, deadline_ns) { a, b =>
            a.original < b.original
        };
    } else {
        annotations.ready = ordering::stable_until(staged_links, annotation_order, deadline_ns) { a, b =>
            a.start < b.start || (a.start == b.start && a.end < b.end)
        };
    }
    annotations.ready
}

fn prepared_annotations(c: Connection, r: rpc::Request) -> bool {
    annotations.ready && annotations.ticket == c.wire.decode_ticket &&
    annotations.provider == c.client.id && annotations.id == r.id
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
        annotations.ready = false;
        if r.method == lsp::Method.DocumentHighlight { publish_highlights(target.window, staged_highlights); }
        else if r.method == lsp::Method.DocumentColor { cache_colors(target.index, provider, staged_colors); }
        else if r.method == lsp::Method.InlayHint { cache_inlays(inlay_windows[target.window], staged_hints, true); }
        else { cache_links(target.index, provider, staged_links, staged_targets); }
        return;
    }
    var starts: i64[>..] = [];
    let doc = document_snapshot(target.index, c.client.encoding, starts);
    if r.method == lsp::Method.DocumentHighlight {
        var ranges: hx::Range[>..] = [];
        var cursor = lsp::PositionCursor {};
        var item .= rpc::first(value);
        while item {
            append_highlight(doc, item, cursor, target.window >= 0, ranges);
            item .= item.next;
        }
        if target.window >= 0 { sort(ranges) { a, b => before_highlight(a, b) }; }
        publish_highlights(target.window, ranges);
    } else if r.method == lsp::Method.DocumentColor {
        var fresh: lsp::DocumentColor[>..] = [];
        lsp::document_colors(doc, value, provider, fresh, target.index, target.priority);
        cache_colors(target.index, provider, fresh);
    } else if r.method == lsp::Method.InlayHint {
        var parsed = lsp::Inlays {};
        lsp::append_inlay_hints(doc, value, provider, parsed, inlay_limit);
        cache_inlays(inlay_windows[target.window], parsed);
    } else {
        var rows: DocumentLink[>..] = [];
        var data: u8[>..] = [];
        var cursor = lsp::PositionCursor {};
        var item .= rpc::first(value);
        while item {
            append_link(doc, item, provider, target.index, cursor, rows, data);
            item .= item.next;
        }
        cache_links(target.index, provider, rows, data);
    }
}
