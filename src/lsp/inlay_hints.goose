// helix-term/src/commands/lsp.rs::compute_inlay_hints_for_all_views and
// helix-view/src/document.rs::request_inlay_hints. A view can scroll back
// into the cached range while its replacement is still in flight.
namespace svc;

import lsp.connections;
import lsp_types.inlay_hint;

struct InlayWindow {
    view: i64, document: i64, top: i64, height: i64, visible: bool = true,
    provider: i64 = 0, version: i64 = -1, limit: i64 = 0, lines: i64 = 0,
    first: i64 = -1, last: i64 = -1,
    pending: i64 = 0, requested_first: i64 = -1, requested_last: i64 = -1,
    failed: bool = false,
}

var inlay_windows: InlayWindow[>..] = [];
var hints = lsp::Inlays {};

// EditorView resets the idle timer on input. Keep the existing mapped
// hints while the cursor is moving, and request only the final viewport.
var inlay_idle = event::Debounce {};

fn defer_inlays(delay: i64) {
    for &win in inlay_windows { win.failed = false; }
    if !inlay_hints || !lsp_enabled { event::dismiss(inlay_idle); return; }
    event::schedule(inlay_idle, rpc::now(), delay);
}

fn inlay_timeout(timeout: i64) -> i64 {
    if !inlay_hints || !lsp_enabled || inlay_idle.deadline < 0 { return timeout; }
    clamp(inlay_idle.deadline - rpc::now(), 0, timeout)
}

fn cancel_inlay(win: InlayWindow) {
    if win.pending <= 0 { return; }
    for c in connections {
        if c.client.id != win.provider { continue; }
        let _ = rpc::cancel(c.wire, win.pending);
        return;
    }
}

fn discard_inlay(win: InlayWindow) {
    cancel_inlay(win);
    let count = hints.items.len;
    lsp::remove_hints(hints, -1, win.view);
    if count != hints.items.len { event::request_redraw(redraw); }
}

fn reset_inlays(provider: i64 = -1) {
    for old, i in inlay_windows {
        if provider >= 0 && provider != old.provider { continue; }
        cancel_inlay(old);
        inlay_windows[i].first = -1;
        inlay_windows[i].pending = 0;
    }
    lsp::remove_hints(hints, provider);
    event::request_redraw(redraw);
}

fn cancel_highlight(win: HighlightWindow) {
    if win.pending <= 0 { return; }
    for c in connections {
        if c.client.id == win.provider { let _ = rpc::cancel(c.wire, win.pending); return; }
    }
}

fn begin_views() {
    for &win in highlight_windows { win.visible = win.view < 0; }
    for &win in inlay_windows { win.visible = false; }
}

fn track_view(view: i64, index: i64, top: i64, height: i64) {
    if !inlay_hints || !lsp_enabled || index < 0 { return; }
    let next = InlayWindow { view: view, document: index, top: max(0, top), height: max(1, height), .. };
    for old, i in inlay_windows {
        if old.view != view { continue; }
        if old.document != index {
            discard_inlay(old);
            inlay_windows[i] = next;
        } else {
            inlay_windows[i].top = next.top;
            inlay_windows[i].height = next.height;
            inlay_windows[i].visible = true;
        }
        return;
    }
    inlay_windows.push(next);
}

fn end_views() {
    for win in highlight_windows { if !win.visible { cancel_highlight(win); } }
    remove_highlights(-1, -1, true);
    var count = 0;
    for win in inlay_windows {
        if !win.visible { discard_inlay(win); continue; }
        inlay_windows[count] = win;
        count++;
    }
    inlay_windows.pop_n(inlay_windows.len - count);
}

fn has_inlays(index: i64) -> bool {
    if index < 0 || hints.items.len == 0 { return false; }
    for win in inlay_windows { if win.document == index { return true; } }
    false
}

fn map_inlays(index: i64, old: const u8[:], transaction: const hx::Transaction&) {
    for win in inlay_windows {
        if win.document != index { continue; }
        var mapping = hx::Mapping {};
        for &hint in hints.items {
            if hint.view == win.view {
                hint.pos = hx::map_endpoint(old, transaction, mapping, hint.pos, hx::Assoc.After);
            }
        }
    }
}

fn covers(win: InlayWindow, first: i64, last: i64) -> bool {
    if first < 0 || win.lines == 0 { return false; }
    let top = min(win.top, win.lines - 1);
    first <= top && last >= min(win.lines, top + win.height)
}

// Rust chooses the first configured server with inlayHintProvider, which
// can differ for each document sharing a pair of processes.
fn inlay_provider(index: i64) -> i64 { document_provider(index, lsp_request::InlayHintRequest) }

fn update_inlay(old: InlayWindow) -> InlayWindow {
    let index = old.document;
    let selected = inlay_provider(index);
    var win = old;
    if selected < 0 {
        if old.provider > 0 {
            discard_inlay(old);
            win.provider = 0;
            win.pending = 0;
        }
        return win;
    }
    let c = connections[selected];
    let version = documents[index].version;
    if win.provider != c.client.id || win.limit != inlay_limit || win.version != version {
        if win.provider != c.client.id || win.limit != inlay_limit { discard_inlay(win); }
        else { cancel_inlay(win); }
        win.provider = c.client.id;
        win.version = version;
        win.limit = inlay_limit;
        win.pending = 0;
        win.first = -1;
        win.failed = false;
    }
    // A failed request is sent again after the next input.
    if win.failed { return win; }
    let cached = covers(win, win.first, win.last);
    if win.pending > 0 {
        if covers(win, win.requested_first, win.requested_last) { return win; }
        cancel_inlay(win);
        win.pending = 0;
    }
    if cached || (index == foreground && c.client.version != version) { return win; }

    var starts: i64[>..] = [];
    let snapshot = document_snapshot(index, c.client.encoding, starts);
    win.lines = lsp::indexed_lines(snapshot.starts);
    let top = min(win.top, win.lines - 1);
    win.requested_first = max(0, top - win.height);
    win.requested_last = min(win.lines, top + 2 * win.height);
    let a = lsp::indexed_start(snapshot.text, snapshot.starts, win.requested_first);
    let b = lsp::indexed_start(snapshot.text, snapshot.starts, win.requested_last);
    var params: u8[>..] = [];
    lsp::text_document(params, stored(documents[index].uri));
    params.append("},\"range\":");
    lsp::write_range(params, lsp::range_to_lsp_range(snapshot, hx::range(a, b)));
    params.push('}');
    let meta = rpc::Request { version: version, context: win.view + 1, .. };
    win.pending = rpc::request(c.wire, lsp_request::InlayHintRequest, params, meta);
    if win.pending > 0 { let _ = rpc::flush(c.wire); }
    win
}

fn poll_inlays() {
    if !inlay_hints || !lsp_enabled { return; }
    if inlay_idle.deadline >= 0 && !event::due(inlay_idle, rpc::now()) { return; }
    for old, i in inlay_windows {
        let next = update_inlay(old);
        inlay_windows[i] = next;
    }
}

fn cache_inlays(win: InlayWindow, parsed: lsp::Inlays&, sorted: bool = false) {
    let limit = unix::document_limit();
    if hints.items.len + parsed.items.len > limit / 64 || hints.labels.len + parsed.labels.len > limit {
        var count = 0;
        var bytes = 0;
        for item in hints.items {
            if item.view == win.view { continue; }
            count++;
            bytes += item.b - item.a;
        }
        if count + parsed.items.len > limit / 64 || bytes + parsed.labels.len > limit { return; }
    }
    lsp::remove_hints(hints, -1, win.view);
    // Keep source order for ties. Hints that snap to the same grapheme
    // are still ordered by the original protocol position.
    if !sorted {
        sort(parsed.items) { a, b => a.original < b.original || (a.original == b.original && a.a < b.a) };
    }
    for item in parsed.items {
        var next = item;
        next.view = win.view;
        next.a = hints.labels.len;
        hints.labels.append(parsed.labels[item.a..item.b]);
        next.b = hints.labels.len;
        hints.items.push(next);
    }
    event::request_redraw(redraw);
}
