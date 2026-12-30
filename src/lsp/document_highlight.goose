// helix-view/src/document.rs::DocumentHighlights. Each view retains its
// last published ranges while a request for the new cursor is pending.
// The document's edits map all its views, including unfocused splits.
namespace svc;

import lsp.storage;
import lsp.position_cache;
import core.transaction;
import platform.linux;

struct HighlightWindow {
    document: i64, view: i64, provider: i64,
    version: i64 = -1, cursor: i64 = -1, pending: i64 = 0,
    ranges: svc_pool::Span = svc_pool::Span {}, visible: bool = true,
}

var highlight_windows: HighlightWindow[>..] = [];
var highlight_ranges = slice_pool<hx::Range> {};

fn highlight_window(index: i64, view: i64) -> i64 {
    for win, i in highlight_windows {
        if win.document == index && win.view == view { return i; }
    }
    -1
}

fn document_highlights(index: i64, view: i64) -> const hx::Range[:] {
    let i = highlight_window(index, view);
    if i < 0 { return highlight_ranges.items[..0]; }
    svc_pool::view(highlight_ranges, highlight_windows[i].ranges)
}

fn has_highlights(index: i64) -> bool {
    for win in highlight_windows {
        if win.document == index && win.ranges.len > 0 { return true; }
    }
    false
}

fn remove_highlights(index: i64 = -1, provider: i64 = -1, invisible: bool = false) {
    var count = 0;
    for win in highlight_windows {
        if (index < 0 || win.document == index) && (provider < 0 || win.provider == provider) &&
           (!invisible || !win.visible) {
            var span = win.ranges;
            svc_pool::release(highlight_ranges, span);
        } else {
            highlight_windows[count] = win;
            count++;
        }
    }
    highlight_windows.pop_n(highlight_windows.len - count);
}

fn map_highlights(index: i64, old: const u8[:], transaction: const hx::Transaction&, length: i64) {
    for &win in highlight_windows {
        if win.document != index || win.ranges.len == 0 { continue; }
        let ranges = svc_pool::view(highlight_ranges, win.ranges);
        var mapping = hx::Mapping {};
        var count = 0;
        // Publication merges overlapping spans. This makes the complete
        // stream of endpoints monotone, so one pass suffices per view.
        for r in ranges {
            let a = hx::map_endpoint(old, transaction, mapping, r.anchor, hx::Assoc.After);
            let b = hx::map_endpoint(old, transaction, mapping, r.head, hx::Assoc.After);
            if a >= length || b <= a { continue; }
            ranges[count] = hx::range(a, min(length, b));
            count++;
        }
        win.ranges.len = count;
    }
}

fn append_highlight(doc: lsp::Document, item: json::WireNode?, cursor: lsp::PositionCursor&,
                    automatic: bool, out: hx::Range[>..]&) {
    let span = lsp::cached_range(doc, lsp::read_range(json::member(item, "range")), cursor);
    if span.anchor < 0 { return; }
    if !automatic { out.push(span); return; }
    let end = if span.head == span.anchor { hx::next_grapheme(doc.text, span.head) } else { span.head };
    if end > span.anchor { out.push(hx::range(span.anchor, end)); }
}

fn before_highlight(a: hx::Range, b: hx::Range) -> bool {
    a.anchor < b.anchor || (a.anchor == b.anchor && a.head < b.head)
}

fn store_highlights(window: i64, ranges: hx::Range[:]) {
    var n = 0;
    for r in ranges {
        if n > 0 && ranges[n - 1].head >= r.anchor {
            ranges[n - 1].head = max(ranges[n - 1].head, r.head);
        } else {
            ranges[n] = r;
            n++;
        }
    }
    let span .= highlight_windows[window].ranges;
    if n == 0 { svc_pool::release(highlight_ranges, span); return; }
    if svc_pool::reserve(highlight_ranges, span, n, unix::document_limit() / 24) {
        svc_pool::replace(highlight_ranges, span, ranges[..n]);
    }
}
