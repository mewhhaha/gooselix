// helix-term/src/handlers/completion/request.rs and ui/completion.rs.
// A response belongs to its provider's document revision. Retain the
// server payload verbatim for completionItem/resolve and track cursor
// positions separately, so editing the filter cannot shift a stale edit.
namespace svc;

import lsp.connections;
import lsp.path;
import lsp.incoming;
import lsp.option_storage;
import stdx.pool;
import stdx.order;
import lsp.position_cache;
import core.completion;
import lsp_types.completion;
import lsp_types.responses;
import tui.text;

struct Response { provider: i64, value: json::WireNode? }
// Menu::refresh_metrics and replace_option track how many options
// occupy each column width. The popup is at most 120 cells wide.
// All larger labels have the same layout within that viewport.
struct CompletionWidths {
    labels: u32[121] = [0;121], kinds: u32[16] = [0;16],
    columns: i64[2] = [0;2],
}

fn change_width(counts: u32[:], widest: i64&, cells: i64, add: bool) {
    let width = min(cells, counts.len - 1);
    if add {
        counts[width]++;
        widest = max(widest, width);
    } else {
        counts[width]--;
        while widest > 0 && counts[widest] == 0 { widest--; }
    }
}

fn measure_option(widths: CompletionWidths&, item: const CachedCompletion&, add: bool) {
    let kind = if item.style >= 0 { 7 } else { lsp::completion_kind(item.kind).len };
    change_width(widths.labels, widths.columns[0], item.cells, add);
    change_width(widths.kinds, widths.columns[1], kind, add);
}

struct CompletionQueue {
    widths: CompletionWidths = CompletionWidths {},
    provider: i64 = 0, incomplete: bool = false,
    data: svc_pool::Span = svc_pool::Span {},
    items: svc_pool::Span = svc_pool::Span {},
    shifts: svc_pool::Span = svc_pool::Span {},
    rows: svc_pool::Span = svc_pool::Span {},
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
    score_version: i64 = -1, score_cursor: i64 = -1,
    matched: svc_pool::Span = svc_pool::Span {}, sparse: bool = false,
}

var completion_queues: CompletionQueue[>..] = [];
// The first keystroke after a request saves each provider's positions
// before the editor replaces the snapshot. No response payload is copied.
var pending_positions: CompletionQueue[>..] = [];
var completion_shifts = slice_pool<lsp::CompletionShift> {};
var completion_matches = slice_pool<u32> {};
root struct Filter {
    version: i64 = -1,
    cursor: i64 = -1,
    text: u8[>..] = [],
    incremental: bool = false,
}
var filter = Filter {};

fn retain_field(data: u8[>..]&, text: const u8[:], base: i64) -> CompletionSpan {
    let a = data.len;
    data.append(text);
    CompletionSpan { base+a, base+data.len }
}

fn cache_option(data: u8[>..]&, item: json::WireNode?, label: const u8[:],
                base: i64 = 0, resolved: bool = false, raw: const u8[:] = "") -> CachedCompletion {
    let name = retain_field(data, label, base);
    let custom, has_filter = json::as_string(json::member(item, "filterText"));
    let filter = if has_filter { retain_field(data, custom, base) } else { name };
    let key, ordered = json::as_string(json::member(item, "sortText"));
    let sort_key = if ordered { retain_field(data, key, base) } else { name };
    let a = data.len;
    if raw.len > 0 { data.append(raw); } else { rpc::value(data, item); }
    let kind = rpc::integer(item, "kind");
    CachedCompletion { label: name, filter: filter, sort_key: sort_key, kind: kind,
                       preselect: rpc::boolean(item, "preselect"), style: lsp::completion_style(item, kind),
                       encoded: CompletionSpan { base+a, base+data.len }, resolved: resolved, .. }
}

fn cached_field(queue: const CompletionQueue&, span: CompletionSpan) -> const u8[:] {
    svc_pool::view(completion_data, queue.data)[span.a..span.b]
}

// Labels that differ only by a printable ASCII suffix can reuse the
// preceding Unicode measurement. Include the first ASCII byte in the
// measured prefix, so the boundary is always between two ASCII bytes.
struct LabelWidth { start: i64 = 0, end: i64 = 0, cells: i64 = 0 }

fn option_width(data: const u8[:], span: CompletionSpan, last: LabelWidth&) -> i64, bool {
    let label = data[span.a..span.b];
    var prefix = 0;
    for ch, i in label {
        if ch < 32 || ch == 127 {
            var clean: u8[>..] = [];
            write_label(clean, label);
            return tui::text_width(clean, 0, 4, 120), false;
        }
        if ch >= 128 { prefix = i + 1; }
    }
    if prefix == 0 { return label.len, true; }
    prefix = min(label.len, prefix + 1);
    if label[..prefix] != data[last.start..last.end] {
        last.start = span.a;
        last.end = span.a + prefix;
        last.cells = tui::text_width(label[..prefix], 0, 4, 120);
    }
    return last.cells + label.len - prefix, true;
}

var local_columns: i64[2] = [0;2];

// A menu's columns fit every option, including those that the typed word
// filters out. A row never shows more than 120 cells of a label.
fn measure_local(label: const u8[:], kind: const u8[:], columns: i64[2]&) {
    if label.len > columns[0] && columns[0] < 120 {
        columns[0] = max(columns[0], tui::text_width(label, 0, 4, 120));
    }
    columns[1] = max(columns[1], kind.len);
}

fn ranked_item(index: i64, local: const Item[:]) -> Item {
    let entry = menu.ranked[ranked_index(index)];
    if entry.priority > 0 {
        if entry.order < listing.count { return path_item(entry.order, filter.cursor); }
        return local[entry.order - listing.count];
    }
    let provider = -(entry.priority as i64);
    let queue .= completion_queues[provider];
    let option .= svc_pool::view(completion_items, queue.items)[entry.order];
    Item {
        kind: ItemKind.Completion, index: filter.cursor, provider: queue.provider,
        completion_queue: provider, completion_option: entry.order,
        resolved: entry.resolved || option.resolved,
        pending: if menu.pending_row == index { menu.pending_request } else { 0 }, ..
    }
}

fn menu_item(index: i64) -> Item {
    if menu.paged { ranked_item(index, menu.items) } else { menu.items[index] }
}

// At most one preview request is on the wire. Pending requests and
// resolved flags are scoped to this menu, even if a queue is reused.
fn set_pending(index: i64, request: i64) {
    if menu.paged {
        menu.pending_row = if request > 0 { index } else { -1 };
        menu.pending_request = request;
    } else { menu.items[index].pending = request; }
}

fn mark_resolved(index: i64) {
    if menu.paged { menu.ranked[ranked_index(index)].resolved = true; }
    else { menu.items[index].resolved = true; }
}

fn completion_payload(item: Item, preview: i64 = -1) -> const u8[:] {
    if preview >= 0 && preview != menu.preview_index { menu.preview_index = -1; }
    if item.completion_queue == PATH_QUEUE { return listing.names[item.a..item.b]; }
    if item.completion_queue < 0 { return menu.data[item.a..item.b]; }
    if item.completion_queue >= completion_queues.len { return ""; }
    let queue .= completion_queues[item.completion_queue];
    if queue.provider != item.provider { return ""; }
    let options = svc_pool::view(completion_items, queue.items);
    if item.completion_option < 0 || item.completion_option >= options.len { return ""; }
    let current = options[item.completion_option].encoded;
    if preview < 0 { return cached_field(queue, current); }
    // A provider appends resolved items to its cache. The preceding
    // byte offsets stay valid even when the pool moves the entire list.
    if menu.preview_index < 0 {
        menu.preview_index = preview;
        menu.preview_a = current.a;
        menu.preview_b = current.b;
    }
    cached_field(queue, CompletionSpan { menu.preview_a, menu.preview_b })
}

// PromptEvent::Update applies a fresh temporary transaction on every
// selection key, including wrapping around a one-entry menu.
fn select_completion(index: i64) {
    menu.preview_index = -1;
    if index >= 0 && index < menu_count() { let _ = completion_payload(menu_item(index), index); }
}

fn reset_queue(queue: CompletionQueue&) {
    svc_pool::release(completion_data, queue.data);
    svc_pool::release(completion_rows, queue.rows);
    svc_pool::release(completion_items, queue.items);
    svc_pool::release(completion_shifts, queue.shifts);
    svc_pool::release(completion_matches, queue.matched);
    queue.widths = CompletionWidths {};
    queue.sparse = false;
    queue.incomplete = false;
    queue.score_version = -1;
    queue.score_cursor = -1;
}

fn clear_positions() {
    for &queue in pending_positions { reset_queue(queue); }
    pending_positions.clear();
}

fn clear_completion_cache() {
    if menu.paged { dismiss(); }
    for &queue in completion_queues { reset_queue(queue); }
    completion_queues.clear();
    filter.version = -1;
    filter.cursor = -1;
    filter.text.clear();
}

// Ranges are in document order. Prepare a complete set of mapped
// positions first. A cursor that crossed a line or an outdated primary
// cursor must not leave the first few entries using the new coordinates.
fn collect_shifts(queue: const CompletionQueue&, cursor: i64, reset: bool,
                  out: lsp::CompletionShift[>..]&) -> bool {
    var doc = document();
    doc.encoding = queue.encoding;
    let count = max(1, buffer.ranges.len);
    if !reset && queue.shifts.len != count { return false; }
    if count > unix::document_limit() / 24 - out.len { return false; }
    let shifts = svc_pool::view(completion_shifts, queue.shifts);
    var positions = lsp::PositionCursor {};
    var previous = 0;
    for i in count {
        let at = if i == buffer.primary { cursor } else { hx::cursor(snapshot_text(), buffer.ranges[i]) };
        if at < previous || !lsp::valid_boundary(doc.text, at) { return false; }
        let pos = if count == 1 { lsp::pos_to_lsp_pos(doc, at) }
                  else { lsp::cached_protocol_position(doc, at, positions) };
        if !reset && pos.line != shifts[i].line { return false; }
        let original = if reset { pos.character } else { shifts[i].original };
        out.push(lsp::CompletionShift { pos.line, original, pos.character });
        previous = at;
    }
    true
}

fn cursor_shifts(queue: CompletionQueue&, cursor: i64, reset: bool) -> bool {
    var fresh: lsp::CompletionShift[>..] = [];
    if !collect_shifts(queue, cursor, reset, fresh) { return false; }
    if reset && !svc_pool::reserve(completion_shifts, queue.shifts, fresh.len, unix::document_limit() / 24) {
        return false;
    }
    svc_pool::replace(completion_shifts, queue.shifts, fresh);
    true
}

// The complete frame stays at the head of the transport. Keep only offsets
// and copied values across polls. Cancellation or an intervening blocking
// request invalidates the ticket without touching the old completion menu.
struct CompletionBatch {
    widths: CompletionWidths = CompletionWidths {},
    ticket: i64 = 0, provider: i64 = 0, next: i64 = -1, ordinal: i64 = 0,
    ready: bool = false, overflow: bool = false, scored: i64 = 0,
    version: i64 = -1, cursor: i64 = -1, last: LabelWidth = LabelWidth {},
}
root struct StagedOptions {
    batch: CompletionBatch = CompletionBatch {},
    options: CachedCompletion[>..] = [],
    data: u8[>..] = [],
    labels: u8[>..] = [],
}
var staged_menu = StagedOptions {};
var option_order = ordering::Order {};
var staged_matcher = fuzzy::Matcher {};

// helix-term/src/handlers/completion/request.rs sorts by sortText
// exactly once, before filtering. Keep equal keys in wire order and
// leave an already visible option in place when it is resolved.
fn order_options(items: CachedCompletion[:], data: const u8[:],
                 order: ordering::Order&, deadline_ns: i64) -> bool {
    return ordering::stable_until(items, order, deadline_ns) { a, b =>
        compare(data[a.sort_key.a..a.sort_key.b], data[b.sort_key.a..b.sort_key.b]) < 0
    };
}

fn prepare_options(c: Connection, array: i64, payload: const u8[:], cursor: i64, deadline_ns: i64) -> bool {
    if staged_menu.batch.ticket != c.wire.decode_ticket {
        ordering::reset(option_order);
        staged_menu.options.clear();
        staged_menu.data.clear();
        staged_menu.labels.clear();
        staged_menu.batch = CompletionBatch {
            ticket: c.wire.decode_ticket, provider: c.client.id,
            next: incoming::first(array), ..
        };
    }
    let limit = unix::document_limit();
    while staged_menu.batch.next >= 0 {
        let item .= incoming::node(staged_menu.batch.next);
        if !lsp::completion_item(item) {
            staged_menu.options.clear();
            staged_menu.data.clear();
            staged_menu.batch.next = -1;
            break;
        }
        let label = rpc::string(item, "label");
        let wire = incoming::array_item(payload, staged_menu.batch.ordinal);
        let room = label.len + rpc::string(item, "filterText").len + rpc::string(item, "sortText").len;
        if staged_menu.options.len >= limit / 128 || staged_menu.data.len + wire.len + room > limit {
            staged_menu.batch.overflow = true;
            break;
        }
        staged_menu.options.push(cache_option(staged_menu.data, item, label, 0, false, wire));
        staged_menu.batch.next = incoming::following(staged_menu.batch.next);
        staged_menu.batch.ordinal++;
        if (staged_menu.batch.ordinal & 63) == 0 && clock_ns() >= deadline_ns { return false; }
    }
    if !staged_menu.batch.overflow && !order_options(staged_menu.options, staged_menu.data, option_order, deadline_ns) {
        return false;
    }
    if staged_menu.batch.version != buffer.version || staged_menu.batch.cursor != cursor {
        // The user can keep typing while the initial completion response
        // is being scored. Retain the wire bytes, order and rendered labels
        // and restart just the scores for the new prefix.
        let prefix = hx::fragment(snapshot_through(cursor), completion::word_edit(snapshot_through(cursor), cursor));
        completion::prepare_filter(staged_matcher, prefix);
        staged_menu.batch.version = buffer.version;
        staged_menu.batch.cursor = cursor;
        staged_menu.batch.scored = 0;
        if staged_queue.ticket == c.wire.decode_ticket {
            svc_pool::release(completion_items, staged_queue.items);
        }
    }
    while !staged_menu.batch.overflow && staged_menu.batch.scored < staged_menu.options.len {
        let item .= staged_menu.options[staged_menu.batch.scored];
        item.score = completion::filter_score(staged_matcher, staged_menu.data[item.filter.a..item.filter.b]);
        let label = staged_menu.data[item.label.a..item.label.b];
        let kind = lsp::completion_kind(item.kind);
        let at = staged_menu.labels.len;
        // Keeping rows next to each other in sorted order avoids chasing
        // the full JSON payload for every match on every keystroke.
        if item.cells < 0 {
            let cells, plain = option_width(staged_menu.data, item.label, staged_menu.batch.last);
            item.cells = cells;
            measure_option(staged_menu.batch.widths, item, true);
            if plain && at + label.len + 1 + kind.len <= limit {
                staged_menu.labels.append(label);
                if kind.len > 0 { staged_menu.labels.push('\t'); staged_menu.labels.append(kind); }
                item.display = CompletionSpan { at, staged_menu.labels.len };
            }
        }
        staged_menu.batch.scored++;
        if (staged_menu.batch.scored & 63) == 0 && clock_ns() >= deadline_ns { return false; }
    }
    if !staged_menu.batch.overflow && !stage_options(c.wire.decode_ticket, staged_menu.options, staged_menu.data,
                                                  staged_menu.labels, deadline_ns) { return false; }
    staged_menu.batch.ready = true;
    true
}

fn commit_queue(queue: CompletionQueue&, items: const CachedCompletion[:], data: const u8[:]) -> bool {
    let limit = unix::document_limit();
    if !pooled::fits(completion_items, items.len, limit / 128) || !pooled::fits(completion_data, data.len, limit) {
        return false;
    }
    svc_pool::replace(completion_data, queue.data, data);
    svc_pool::replace(completion_items, queue.items, items);
    true
}

fn cache_response(queue: CompletionQueue&, source: Response, cursor: i64) -> bool {
    queue.provider = source.provider;
    queue.incomplete = rpc::boolean(source.value, "isIncomplete");
    queue.encoding = buffer.encoding;
    for c in connections {
        if c.client.id == queue.provider && c.client.initialized { queue.encoding = c.client.encoding; break; }
    }
    for &pending in pending_positions {
        if pending.provider == source.provider && pending.shifts.len > 0 {
            if pending.encoding != queue.encoding { return false; }
            svc_pool::release(completion_shifts, queue.shifts);
            queue.shifts = pending.shifts;
            pending.shifts = svc_pool::Span {};
            break;
        }
    }
    if queue.shifts.len == 0 && !cursor_shifts(queue, cursor, true) { return false; }
    if staged_menu.batch.ready && staged_menu.batch.provider == source.provider &&
       staged_menu.batch.ticket == incoming::packet.state.ticket {
        staged_menu.batch.ready = false;
        queue.widths = staged_menu.batch.widths;
        queue.score_version = staged_menu.batch.version;
        queue.score_cursor = staged_menu.batch.cursor;
        if staged_queue.ticket == staged_menu.batch.ticket {
            queue.data = staged_queue.data;
            queue.items = staged_queue.items;
            queue.rows = staged_queue.rows;
            staged_queue = PendingOptions {};
            return true;
        }
        if staged_menu.batch.overflow || !commit_queue(queue, staged_menu.options, staged_menu.data) {
            status("Completion list exceeds memory limit", event::Severity.Error);
            return false;
        }
        if pooled::fits(completion_rows, staged_menu.labels.len, unix::document_limit()) {
            svc_pool::replace(completion_rows, queue.rows, staged_menu.labels);
        }
        return true;
    }
    let list .= if rpc::array(source.value) { source.value } else { json::member(source.value, "items") };
    var data: u8[>..] = [];
    var items: CachedCompletion[>..] = [];
    var item .= rpc::first(list);
    while item {
        if !lsp::completion_item(item) { items.clear(); break; }
        items.push(cache_option(data, item, rpc::string(item, "label")));
        item .= item.next;
    }
    var order = ordering::Order {};
    let _ = order_options(items, data, order, -1);
    var last = LabelWidth {};
    for &option in items {
        let cells, _ = option_width(data, option.label, last);
        option.cells = cells;
        measure_option(queue.widths, option, true);
    }
    commit_queue(queue, items, data)
}

fn cache_completions(sources: const Response[:], cursor: i64) {
    clear_completion_cache();
    for source in sources {
        if !rpc::nonnull(source.value) { continue; }
        completion_queues.push(CompletionQueue {});
        if !cache_response(completion_queues[completion_queues.len - 1], source, cursor) {
            reset_queue(completion_queues[completion_queues.len - 1]);
            completion_queues.pop_n(1);
        }
    }
}

fn completion_offsets(provider: i64) -> const lsp::CompletionShift[:] {
    if filter.version == buffer.version {
        for queue in completion_queues {
            if queue.provider == provider { return svc_pool::view(completion_shifts, queue.shifts); }
        }
    }
    completion_shifts.items[..0]
}

fn filter_active() -> bool {
    menu.version == filter.version && (menu.paged ||
        (menu.items.len > 0 && menu.items[0].kind == ItemKind.Completion && menu.items[0].row != 3))
}

// The filter is the word that the list opened on with the letters typed since.
// Pasted text and deletions ahead leave it alone, and one character leaves it
// for each deletion, also if the word at the cursor is a different one by now.
fn change_filter(cursor: i64, waiting: bool = false) -> bool {
    if !filter_active() && !(waiting && menu.version == filter.version) { return false; }
    if cursor <= 0 || cursor > buffer.length || filter.version == buffer.version { return false; }
    let word = completion::word_edit(snapshot_through(cursor), cursor);
    if waiting {
        let prefix = hx::fragment(snapshot_through(cursor), word);
        if prefix.len == 0 ||
            (!starts_with(prefix, filter.text) && !starts_with(filter.text, prefix)) { return false; }
        if !advance_shifts(cursor) { return false; }
        filter_word(cursor);
        return true;
    }
    if cursor > filter.cursor {
        if word.anchor == cursor || !advance_shifts(cursor) { return false; }
        filter.text.append(snapshot_through(cursor)[hx::prev_char(snapshot_through(cursor), cursor)..cursor]);
        return true;
    }
    let kept = if filter.text.len == 0 { 0 } else { hx::prev_char(filter.text, filter.text.len) };
    if kept == 0 || !advance_shifts(cursor) { return false; }
    filter.text.resize(kept, 0);
    true
}

fn filter_word(cursor: i64) {
    filter.text.clear();
    filter.text.append(hx::fragment(snapshot_through(cursor), completion::word_edit(snapshot_through(cursor), cursor)));
}

fn advance_shifts(cursor: i64) -> bool {
    // A provider with an incomplete list may have a newer base revision.
    // Validate every provider before advancing any of them.
    var fresh: lsp::CompletionShift[>..] = [];
    for queue in completion_queues {
        if !collect_shifts(queue, cursor, false, fresh) { return false; }
    }
    var at = 0;
    for queue in completion_queues {
        let past = at + queue.shifts.len;
        svc_pool::view(completion_shifts, queue.shifts).copy_from(fresh[at..past]);
        at = past;
    }
    true
}
