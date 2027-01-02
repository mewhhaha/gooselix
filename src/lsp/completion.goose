// Completion providers and transactions shared by manual and automatic requests.
namespace svc;

import stdx.cpu;
import core.transaction;
import lsp.documents;
import lsp.position_cache;
import lsp.path;
import lsp.filter;
import lsp.connections;
import lsp_types.completion;
import lsp.resolve;

root struct WordList {
    options: u8[>..] = [],
    ready: bool = false,
    partial: bool = false,
    pattern: u8[>..] = [],
}
var word_list = WordList {};

fn completion_options(replace: bool, preview: bool) {
    preferences.replace = replace;
    preferences.preview = preview;
}

fn set_completion(allow_words: bool, allow_paths: bool = true, word_trigger: i64 = 7, asynchronous: bool = false) {
    if preferences.background != asynchronous || preferences.words != allow_words { publish_words(); }
    preferences.background = asynchronous;
    preferences.word_minimum = clamp(word_trigger, 1, 255);
    preferences.words = allow_words;
    preferences.paths = allow_paths;
}

fn words_enabled() -> bool {
    let source = word_document();
    if source >= 0 { return index_enabled(documents[source]); }
    preferences.words
}

fn paths_enabled() -> bool {
    let source = word_document();
    if source >= 0 && documents[source].paths >= 0 { return documents[source].paths == 1; }
    preferences.paths
}

fn word_threshold() -> i64 {
    let source = word_document();
    if source >= 0 && documents[source].trigger > 0 { return documents[source].trigger; }
    preferences.word_minimum
}

// helix-term/src/handlers/completion.rs::trigger_auto_completion. The
// start of the buffer ends the search as if enough letters were typed.
fn typed_letters(text: const u8[:], cursor: i64, needed: i64) -> bool {
    var p = cursor;
    for _ in needed {
        if p == 0 { return true; }
        p = hx::prev_char(text, p);
        if !hx::char_is_word(hx::char_at(text, p)) { return false; }
    }
    true
}

// helix-term/src/handlers/completion/word.rs measures the whole word that
// the cursor is in, including the letters after the cursor.
fn long_word(text: const u8[:], cursor: i64, needed: i64) -> bool {
    var p = hx::move_word(text, hx::point(cursor), 1, false, false, hx::Words.Word, false).head;
    if p == cursor { return false; }
    for _ in needed {
        if p >= text.len || !hx::char_is_word(hx::char_at(text, p)) { return false; }
        p = hx::next_grapheme(text, p);
    }
    true
}

root struct LocalItems {
    items: Item[>..] = [],
    labels: u8[>..] = [],
}

fn local_item(items: LocalItems&, label: const u8[:], start: i64, cursor: i64) {
    let a = items.labels.len;
    items.labels.append(label);
    items.items.push(Item {
        kind: ItemKind.Completion, a: a, b: items.labels.len, start: start, end: cursor,
        row: 1, index: cursor, ..
    });
}

// The parent retains membership flags while the worker owns the dictionary.
// After cancellation or a dropped update, rebuild from the next snapshots.
fn stop_word_index(wait: bool = false) {
    if word_work::active() || word_work::pool.invalid {
        for &doc in documents { doc.indexed = false; }
        word_index::clear();
    }
    word_work::stop(wait);
}

fn watch_local_completions(w: unix::Wakeups&) {
    if word_work::pool.exited.len > 0 || path_work::worker.exited.len > 0 { unix::wake_within(w, 5); }
    unix::watch(w, path_work::worker.socket);
    if word_work::pool.pending == 0 || busy() || holding_paths() { return; }
    for worker in word_work::pool.workers { if !worker.ready { unix::watch(w, worker.fd); } }
}

fn awaiting_local_completion() -> bool { word_work::pool.pending > 0 || path_work::active() }
fn cancel_word_request() { word_work::cancel(); }
fn cancel_local_completion() {
    cancel_word_request();
    path_work::cancel();
}

fn prepare_word_index() -> bool {
    let source = word_document();
    expire_words(rpc::now());
    if word_work::pool.invalid || (!preferences.background && word_work::active()) { stop_word_index(); }
    if word_work::active() {
        for doc, i in documents { index_document_words(i, index_enabled(doc)); }
        if !word_work::pool.invalid { return true; }
        stop_word_index();
    }
    var bytes = if source < 0 { buffer.length } else { 0 };
    for doc, i in documents {
        if doc.version >= 0 && index_enabled(doc) {
            bytes += if i == source { buffer.length } else { stored(doc.text).len };
        }
    }
    if preferences.background && bytes >= 256*1024 {
        // A 1 MiB snapshot holds roughly the fork's parallel threshold
        // of 32,768 ordinary labels at 32 bytes per candidate.
        let count = if bytes >= 1024*1024 { cpu::workers(cpu::parallelism()) } else { 1 };
        let started = word_work::start(count) {
            word_index::clear();
            for doc, i in documents {
                if doc.version < 0 || !index_enabled(doc) { continue; }
                if i == source { word_index::adjust(snapshot_text(), 1); }
                else { word_index::adjust(stored(doc.text), 1); }
                word_delay::rewind(i);
            }
            if source < 0 { word_index::adjust(snapshot_text(), 1); word_delay::rewind(-1); }
        };
        if started {
            word_index::clear();
            for &doc in documents { doc.indexed = doc.version >= 0 && index_enabled(doc); }
            return true;
        }
    }
    for doc, i in documents { index_document_words(i, index_enabled(doc)); }
    false
}

// Helix asks for words once, when it opens the menu. Later letters only
// filter that list, so a request without a word never offers any.
fn request_words(cursor: i64, auto: bool) {
    word_list.options.clear();
    word_list.partial = false;
    word_list.ready = true;
    let edit = completion::word_edit(snapshot_through(cursor), cursor);
    if !words_enabled() || edit.anchor >= cursor { return; }
    if auto && !long_word(snapshot_through(cursor), cursor, word_threshold()) { return; }
    find_words(snapshot_through(cursor)[edit.anchor..cursor], 3);
}

fn find_words(query: const u8[:], divisor: i64) {
    word_list.pattern.clear();
    word_list.pattern.append(query);
    word_list.ready = false;
    if prepare_word_index() {
        if word_work::request(query, divisor) || !word_work::pool.invalid { return; }
        stop_word_index();
        for doc, i in documents { index_document_words(i, index_enabled(doc)); }
    }
    let untracked = word_document() < 0;
    if untracked { word_index::adjust(snapshot_text(), 1); word_delay::rewind(-1); }
    word_list.options.clear();
    word_index::matches(query) { word =>
        if word != query { word_list.options.append(word); word_list.options.push(0); }
    };
    word_list.partial = false;
    word_list.ready = true;
    if untracked { word_delay::replay(-1); word_index::adjust(snapshot_text(), -1); }
}

fn word_items(items: LocalItems&, cursor: i64, divisor: i64) {
    let edit = completion::word_edit(snapshot_through(cursor), cursor);
    let query = snapshot_through(cursor)[edit.anchor..cursor];
    // An edit discards an unanswered lookup. A full page alone cannot rule
    // out a better match, so show its matches while the worker looks again.
    let stale = if word_list.ready { word_list.partial && query != word_list.pattern }
                else { word_work::pool.pending == 0 || query != word_list.pattern };
    if stale && query.len > 0 { find_words(query, divisor); }
    for label in split(word_list.options, 0) {
        if label.len > 0 { local_item(items, label, edit.anchor, cursor); }
    }
}

fn poll_local_completions() {
    let words = word_work::receive();
    let paths = receive_paths();
    if !words && !paths { return; }
    if filter.version != buffer.version || menu.version != filter.version || filter.cursor != viewpoint.cursor ||
       (menu_count() > 0 && menu_item(0).kind != ItemKind.Completion) { return; }
    let visible = menu_count() > 0;
    if words {
        word_list.options.clear();
        word_list.partial = word_work::pool.found.len == word_index::PAGE;
        word_work::provider_order(word_list.options);
        word_list.ready = true;
    }
    if paths { listing.count = listing.options.len; }
    render_completions(filter.cursor, filter.incremental);
    result.refresh_menu = visible;
}

// The menu scores all providers against the same word fragment. The
// replacement still covers the full filename, including punctuation.
fn score_paths(cursor: i64, matcher: fuzzy::Matcher&, divisor: i64, cutoff: i64,
               incremental: bool, candidates: Ranked[>..]&) {
    if listing.count == 0 || !paths_enabled() { return; }
    var dir: u8[>..] = [];
    var file: u8[>..] = [];
    let start = path_at_cursor(cursor, dir, file);
    if start < 0 || dir != listing.source { return; }
    listing.start = start;
    local_columns = listing.columns;
    inline fn include(index: i64, raw: i64) {
        let score = raw / divisor;
        candidates.push(Ranked { score, score <= cutoff, false, 1, index as u32, .. });
    }
    // Reserve room for a complete match set. An oversized directory
    // uses just the previous match bit in each option.
    let capacity = min(unix::document_limit(), 8388608) / bytes_of([PathHit { 0, 0 }]).len;
    let cached = listing.count >= 1024 && listing.count <= capacity;
    var prior = -1;
    if cached {
        for &entry, slot in path_filters {
            if entry.query == filter.text {
                for hit in path_hits[entry.first..entry.past] { include(hit.index, hit.raw); }
                return;
            }
            if incremental && starts_with(filter.text, entry.query) &&
               (prior < 0 || entry.query.len > path_filters[prior].query.len) { prior = slot; }
        }
        if path_filters.len == 8 || path_hits.len+listing.count > capacity {
            path_filters.clear();
            path_hits.clear();
            prior = -1;
        }
    }
    let save = cached && filter.text.len <= 256;
    let letters = path_letters(filter.text);
    let first = path_hits.len;
    fn check(i: i64) {
        let option .= listing.options[i];
        if !cached && incremental && !option.matched { return; }
        if letters != 0xffffffff && (option.letters & letters) != letters { option.matched = false; return; }
        let offset = if i == 0 { 0 } else { listing.options[i-1].end as i64 };
        let label = listing.names[offset..option.end];
        let raw = completion::filter_score(matcher, label);
        option.matched = raw >= 0;
        if raw < 0 { return; }
        include(i, raw);
        if save { path_hits.push(PathHit { i as u32, raw as i32 }); }
    }
    // A longer prefix only needs to examine the earlier hits. The order
    // is still directory order, even after displaying a ranked page.
    if prior >= 0 && path_filters[prior].past-path_filters[prior].first < listing.count {
        for p in path_filters[prior].first..path_filters[prior].past { check(path_hits[p].index); }
    } else {
        for i in listing.count { check(i); }
    }
    if save {
        var entry = PathFilter { first: first, past: path_hits.len, .. };
        entry.query.append(filter.text);
        path_filters.push(entry);
    }
}

fn complete(items: json::WireNode?, cursor: i64, auto: bool = false, provider: i64 = 0) {
    let source = [Response { provider, items }];
    completions(source, cursor, auto);
}

// The fork sorts each server's response by sortText before scoring. The
// menu then orders strong matches first, followed by preselected entries,
// signed provider priority, match score and original list position.
inline fn better_completion(a: const Ranked&, b: const Ranked&) -> bool {
    if a.weak != b.weak { return !a.weak; }
    if a.preselect != b.preselect { return a.preselect; }
    if a.priority != b.priority { return a.priority < b.priority; }
    if a.score != b.score { return a.score > b.score; }
    a.order < b.order
}

// Within a provider, equal scores already occur in stable sortText order.
// Most menus contain only a few distinct scores. Reuse that ordering with
// a stable counting pass, falling back to tuple comparison for sparse keys.
fn order_matches(candidates: Ranked[>..]&, output: u32[>..]&) {
    let count = candidates.len;
    if count < 2 { return; }
    var ordered = true;
    var span = 1;
    for &item, i in candidates {
        span = max(span, item.score + 1);
        if ordered && i > 0 && better_completion(item, candidates[i - 1]) { ordered = false; }
    }
    if ordered { return; }
    let providers = completion_queues.len + 1;
    let size = 4 * providers * span;
    if count < 256 || size > 4 * count {
        sort(candidates) { a, b => better_completion(a, b) };
        return;
    }
    inline fn bucket(item: const Ranked&) -> i64 {
        let group = (if item.weak { 2 } else { 0 }) + (if item.preselect { 0 } else { 1 });
        let provider = providers - 2 + item.priority;
        return (group * providers + provider) * span + span - item.score - 1;
    }
    var starts: u32[>..] = [];
    starts.resize(size, 0);
    for &item in candidates { starts[bucket(item)]++; }
    var prior: u32 = 0;
    for &offset in starts {
        let n = offset;
        offset = prior;
        prior += n;
    }
    output.resize(count, 0);
    for &item, i in candidates {
        let at = bucket(item);
        output[starts[at]] = i as u32;
        starts[at]++;
    }
}

fn completions(sources: const Response[:], cursor: i64, auto: bool) {
    cache_completions(sources, cursor);
    show_completions(cursor, auto);
}

fn show_completions(cursor: i64, auto: bool, prepared: bool = false) {
    cancel_word_request();
    request_words(cursor, auto);
    if !prepared { cache_paths(cursor, paths_enabled(), preferences.background); }
    filter_word(cursor);
    render_completions(cursor, false);
    if !preferences.background && menu_count() == 0 && !auto { status("No completions available"); }
}

// -1 normal, -2 deprecated, otherwise an RGB swatch and an optional
// 0x1000000 deprecation flag. Keep the row order after fuzzy ranking.
fn completion_styles() -> const i64[:] { menu.styles[..] }

// A longer filter only visits previous matches. Keep sparse indices in
// provider order, before ranking, so ties retain the original sortText
// order. Dense scans avoid an extra indirection for each option.
fn score_provider(queue: CompletionQueue&, matcher: fuzzy::Matcher&, cursor: i64, priority: i64,
                  divisor: i64, cutoff: i64, incremental: bool, candidates: Ranked[>..]&) {
    let have_scores = queue.score_version == buffer.version && queue.score_cursor == cursor;
    let data = svc_pool::view(completion_data, queue.data);
    let lines = svc_pool::view(completion_rows, queue.rows);
    let options = svc_pool::view(completion_items, queue.items);
    let first = candidates.len;
    fn score(i: i64) {
        let item .= options[i];
        if incremental && item.score == -1 { return; }
        if !have_scores || item.score == -2 {
            let display = lines.len > 0 && item.display.b > item.display.a && item.label == item.filter;
            let label = if display { lines[item.display.a..item.display.a + item.label.b - item.label.a] }
                        else { data[item.filter.a..item.filter.b] };
            item.score = completion::filter_score(matcher, label, display);
        }
        if item.score < 0 { return; }
        let value = item.score / divisor;
        candidates.push(Ranked { value, value <= cutoff, item.preselect, (-priority) as i32, i as u32, .. });
    }
    if queue.sparse && (incremental || have_scores) {
        for i in svc_pool::view(completion_matches, queue.matched) { score(i); }
    } else {
        for i in options.len { score(i); }
    }
    queue.score_version = buffer.version;
    queue.score_cursor = cursor;
    let count = candidates.len - first;
    queue.sparse = options.len >= 1024 && count * 3 <= options.len &&
                   svc_pool::reserve(completion_matches, queue.matched, count, unix::document_limit() / 4);
    if queue.sparse {
        queue.matched.len = count;
        let hits = svc_pool::view(completion_matches, queue.matched);
        for &item, i in candidates[first..] { hits[i] = item.order; }
    }
}

let PAGE_COMPLETIONS = 4096;

fn local_kind(entry: Item) -> const u8[:] {
    if entry.row == 1 { "word" } else { path_kind(entry.col) }
}

// Short lists are formatted at publication. For large lists only the
// visible rows need labels and styles. Both use the same formatting and
// the same absolute indices for preview, resolve and acceptance.
fn completion_page(first: i64, end: i64, rows: u8[>..]&, styles: i64[>..]&) {
    for index in first..end {
        if index > first { rows.push('\n'); }
        let entry = menu_item(index);
        if entry.completion_queue < 0 {
            write_label(rows, completion_payload(entry));
            if entry.a == entry.b { rows.push(' '); }
            format(rows, "\t", local_kind(entry));
            styles.push(-1);
            continue;
        }
        let queue .= completion_queues[entry.completion_queue];
        let item .= svc_pool::view(completion_items, queue.items)[entry.completion_option];
        if queue.rows.len > 0 && item.display.b > item.display.a {
            rows.append(svc_pool::view(completion_rows, queue.rows)[item.display.a..item.display.b]);
        } else {
            write_label(rows, cached_field(queue, item.label));
            if item.label.a == item.label.b { rows.push(' '); }
            let kind = lsp::completion_kind(item.kind);
            if kind.len > 0 { format(rows, "\t", kind); }
        }
        styles.push(item.style);
    }
}

fn render_completions(cursor: i64, incremental: bool) {
    begin_menu(pick::Table.Menu, buffer.version, true);
    local_columns = [0;2];
    filter.version = buffer.version;
    filter.cursor = cursor;
    filter.incremental = incremental;
    let divisor = if incremental { 2 } else { 3 };
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, filter.text);
    let cutoff = (7 + matcher.needle.len * 14) / 3;
    let candidates .= menu.ranked;
    // Start in provider priority order. A common prefix produces
    // many equal scores, so the already-sorted fast path applies.
    for offset in completion_queues.len {
        let priority = completion_queues.len - 1 - offset;
        let queue .= completion_queues[priority];
        score_provider(queue, matcher, cursor, priority, divisor, cutoff, incremental, candidates);
    }
    score_paths(cursor, matcher, divisor, cutoff, incremental, candidates);
    var local = LocalItems {};
    word_items(local, cursor, divisor);
    var label: u8[>..] = [];
    for entry, i in local.items {
        let text = local.labels[entry.a..entry.b];
        label.clear();
        write_label(label, text);
        measure_local(label, local_kind(entry), local_columns);
        let raw = completion::filter_score(matcher, text);
        if raw < 0 { continue; }
        let score = raw / divisor;
        candidates.push(Ranked { score, score <= cutoff, false, 1, (listing.count + i) as u32, .. });
    }
    if candidates.len == 0 { return; }
    order_matches(candidates, menu.order);
    menu.data.append(local.labels);
    if candidates.len >= PAGE_COMPLETIONS {
        menu.items.append(local.items);
        menu.paged = true;
        result.paged_completion = true;
    } else {
        for index in candidates.len { menu.items.push(ranked_item(index, local.items)); }
        completion_page(0, candidates.len, result.menu, menu.styles);
        menu.ranked.clear();
        menu.order.clear();
    }
    event::request_redraw(redraw);
}

fn replace_incomplete(provider: i64, cursor: i64, value: json::WireNode?) {
    if !filter_active() || filter.version != buffer.version || filter.cursor != cursor { return; }
    for &queue in completion_queues {
        if queue.provider != provider || !queue.incomplete { continue; }
        reset_queue(queue);
        if !cache_response(queue, Response { provider, value }, cursor) { reset_queue(queue); }
        render_completions(cursor, false);
        result.empty_menu = menu_count() == 0 && !awaiting_local_completion();
        return;
    }
}

// All cursors in a completion use the same snippet source. The document
// resolver only varies its indentation and whether the cursor leads a line.
// Reuse that expansion for equal indentation, especially on long lines.
struct SnippetPosition {
    start: i64 = -1, end: i64 = -1, content: i64 = -1,
    indent: i64 = -1, length: i64 = 0, leading: bool = false, parsed: bool = false,
}

fn render_at(source: const u8[:], at: i64, pos: SnippetPosition&, dst: snippet::Rendered&,
             newline: const u8[:]) -> bool {
    if at < pos.start || at > pos.end {
        pos.start = hx::line_start(snapshot_text(), at);
        pos.end = hx::line_end(snapshot_text(), at);
        pos.content = pos.start;
        while pos.content < pos.end && hx::char_is_space(hx::char_at(snapshot_text(), pos.content)) {
            pos.content = hx::next_char(snapshot_text(), pos.content);
        }
    }
    let indent = snapshot_text()[pos.start..min(at, pos.content)];
    let leading = at <= pos.content;
    if pos.indent >= 0 && pos.leading == leading &&
       snapshot_text()[pos.indent..pos.indent + pos.length] == indent { return pos.parsed; }
    pos.indent = pos.start;
    pos.length = indent.len;
    pos.leading = leading;
    dst.text.clear();
    dst.choices.clear();
    dst.stops.clear();
    dst.steps = 0;
    dst.overflow = false;
    let context = snippet::Context {
        indent: indent, newline: newline, spaces: buffer.spaces, tab_width: buffer.tab_width,
        at_newline: leading, ..
    };
    pos.parsed = snippet::render(source, context, dst);
    pos.parsed
}

// Active snippets store selected ranges and six-word stops in separate
// arrays. A snippet without a final tabstop gains one at insertion.
fn add_stops(stops: snippet::Active&, rendered: const snippet::Rendered&, at: i64, limit: i64) -> bool {
    let count = rendered.stops.len;
    let extra = if count == 0 || rendered.stops[count - 1].id != 0 { 1 } else { 0 };
    if stops.spans.len >= limit / 32 || count + extra > limit / 48 - stops.stops.len ||
       rendered.choices.len > limit - stops.choices.len { return false; }
    snippet::insert(stops, rendered, at);
    true
}

struct Insertion { start: i64, end: i64, additional: i64 }

fn primary_forward() -> bool {
    if buffer.primary < 0 || buffer.primary >= buffer.ranges.len { return true; }
    let r = buffer.ranges[buffer.primary];
    r.head >= r.anchor
}

fn completion_ranges(cursor: i64, target: hx::Range, out: hx::Range[>..]&, row: i64 = 0,
                     original: bool = false, located: bool = true) -> i64 {
    if row == 2 { path_ranges(cursor, target, out); return target.anchor; }
    // WordEditContext computes each prefix independently. Translating an
    // equal suffix (as for an LSP TextEdit) leaves part of longer prefixes.
    if row == 1 && buffer.primary >= 0 && buffer.primary < buffer.ranges.len &&
       hx::cursor(snapshot_text(), buffer.ranges[buffer.primary]) == cursor {
        completion::word_edits(snapshot_text(), buffer.ranges, buffer.primary, out);
        return target.anchor;
    }
    if buffer.primary < 0 || buffer.primary >= buffer.ranges.len {
        out.push(target);
        return target.anchor;
    }
    // LSP edits follow Transaction::change_by_selection_ignore_overlapping.
    // Keep document order and allow touching intervals. If a replacement has
    // consumed the primary, the cursor before it takes over once another one
    // follows, else the first cursor.
    var primary = target.anchor;
    var before = -1;
    var last = 0;
    for r, i in buffer.ranges {
        let at = hx::cursor(snapshot_text(), r);
        let candidate = if i == buffer.primary { target }
                        else if !located { lsp::find_completion_range(snapshot_text(), preferences.replace, at) } else {
            lsp::completion_range(snapshot_text(), cursor, target, preferences.replace, at)
        };
        if candidate.anchor < last {
            if i == buffer.primary && out.len > 0 {
                primary = out[0].anchor;
                before = out[out.len - 1].anchor;
            }
            continue;
        }
        if before >= 0 { primary = before; before = -1; }
        out.push(if original { r } else { candidate });
        last = candidate.head;
    }
    primary
}

// Render only the primary insertions. Additional edits, e.g. importing a
// symbol, enter history and reach the server only after the user accepts.
fn render_preview(ranges: const hx::Range[:], text: const u8[:], is_snippet: bool, primary: i64,
                  out: u8[>..]&, edits: Edit[>..]&, selections: hx::Range[>..]&, select_stops: bool) -> i64 {
    let limit = unix::document_limit();
    let data_start = out.len;
    let edit_start = edits.len;
    var ready = false;
    defer {
        if !ready { out.pop_n(out.len - data_start); edits.pop_n(edits.len - edit_start); }
    }
    var stops = snippet::Active {};
    var rendered = snippet::Rendered {};
    var pos = SnippetPosition {};
    let newline = if is_snippet { hx::auto_detect_line_ending(snapshot_text()) } else { "\n" };
    var delta = 0;
    var selected = -1;
    var last = 0;
    if ranges.len > limit / 32 - edits.len { return -1; }
    for r in ranges {
        if r.anchor < last || r.head < r.anchor || r.head > buffer.length { continue; }
        let start = out.len;
        if is_snippet && render_at(text, r.anchor, pos, rendered, newline) {
            if rendered.text.len > limit - start ||
               (select_stops && !add_stops(stops, rendered, r.anchor + delta, limit)) { return -1; }
            out.append(rendered.text);
        } else {
            if rendered.overflow || text.len > limit - start { return -1; }
            out.append(text);
        }
        if r.anchor == primary { selected = edits.len; }
        delta += (out.len - start) - (r.head - r.anchor);
        edits.push(Edit { r.anchor, r.head, start, out.len });
        last = r.head;
    }
    if selected < 0 || delta > limit - buffer.length || stops.stops.len > limit / 32 - selections.len {
        return -1;
    }
    ready = true;
    if stops.stops.len > 0 {
        snippet::activate(stops);
        snippet::selections(stops, selections, primary_forward());
        return snippet::initial_primary(stops, selected);
    }
    selected
}

fn completion_preview(index: i64, out: u8[>..]&, edits: Edit[>..]&, selections: hx::Range[>..]&,
                      select_stops: bool = true) -> i64 {
    if !preferences.preview || index < 0 || index >= menu_count() ||
       (menu.version >= 0 && menu.version != buffer.version) { return -1; }
    let item = menu_item(index);
    if item.kind != ItemKind.Completion { return -1; }
    let bytes = completion_payload(item, index);
    var ranges: hx::Range[>..] = [];
    if item.row != 0 {
        let primary = completion_ranges(item.index, hx::range(item.start, item.end), ranges, item.row);
        return render_preview(ranges, bytes, false, primary, out, edits, selections, select_stops);
    }
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let value, err = json::parse(bytes, parsed, decoded);
    if err.len > 0 { return -1; }
    var doc = document();
    for c in connections {
        if c.client.id == item.provider && c.client.initialized { doc.encoding = c.client.encoding; break; }
    }
    let edit = lsp::completion_edit(doc, value, item.index, preferences.replace, completion_offsets(item.provider));
    if edit.range.anchor < 0 { return -1; }
    let primary = completion_ranges(item.index, edit.range, ranges, 0, false, edit.located);
    render_preview(ranges, edit.text, edit.snippet, primary, out, edits, selections, select_stops)
}

fn completion_preview(index: i64, out: u8[>..]&, edits: Edit[>..]&) -> i64 {
    var ignored: hx::Range[>..] = [];
    completion_preview(index, out, edits, ignored, false)
}

fn completion_preview(index: i64, out: u8[>..]&) -> i64, i64 {
    var edits: Edit[>..] = [];
    var data: u8[>..] = [];
    let selected = completion_preview(index, data, edits);
    if selected < 0 { return -1, -1; }
    let e = edits[selected];
    out.append(data[e.a..e.b]);
    return e.start, e.end;
}

fn insert_completion(cursor: i64, target: hx::Range, text: const u8[:], is_snippet: bool, located: bool,
                     extra: json::WireNode?, row: i64 = 0, provider: i64 = -1,
                     budget: hx::EditBudget = hx::EditBudget {}) {
    // A single replacement can expand at every cursor. Keep the entire
    // service action private until it fits the document, undo and snippet
    // capacities. A rejected completion cannot change the active snippet.
    let limit = unix::document_limit();
    let data_start = result.data.len;
    let edit_start = result.edits.len;
    let first = result.selections.len;
    let original = result.primary;
    var failure = hx::EditFailure.Document;
    defer {
        if failure != hx::EditFailure.None {
            result.data.pop_n(result.data.len - data_start);
            result.edits.pop_n(result.edits.len - edit_start);
            result.selections.pop_n(result.selections.len - first);
            result.primary = original;
            result.status.clear();
            result.status.append(if failure == hx::EditFailure.Document {
                "Edit exceeds the document size limit for this build"
            } else if failure == hx::EditFailure.History {
                "Edit exceeds the undo history size limit for this build"
            } else { "Too many completion changes or tabstops for this build" });
            result.error = true;
            event::request_redraw(redraw);
        }
    }
    var ranges: hx::Range[>..] = [];
    let primary = if target.anchor < 0 { -1 }
                  else { completion_ranges(cursor, target, ranges, row, false, located) };
    var edits: Insertion[>..] = [];
    let max_edits = limit / 32 - edit_start;
    if ranges.len > max_edits { failure = hx::EditFailure.Changes; return; }
    for r in ranges { edits.push(Insertion { r.anchor, r.head, -1 }); }
    var additional: lsp::TextEdit[>..] = [];
    let _ = lsp::read_edits(extra, additional);
    var positions = lsp::PositionCursor {};
    let offsets = completion_offsets(provider);
    let doc = document();
    for e, i in additional {
        let range = lsp::shifted_completion(e.range, offsets);
        let a = lsp::cached_position(doc, range.start, positions);
        let b = lsp::cached_position(doc, range.end, positions);
        if a < 0 || b < a || (a < target.head && target.anchor < b) { continue; }
        if edits.len >= max_edits { failure = hx::EditFailure.Changes; return; }
        edits.push(Insertion { a, b, i });
    }
    if additional.len > 0 {
        sort(edits) { a, b => a.start < b.start || (a.start == b.start && a.end < b.end) };
    }
    var delta = 0;
    var last = 0;
    var index = 0;
    var inserted = snippet::Active {};
    var rendered = snippet::Rendered {};
    var pos = SnippetPosition {};
    let newline = if is_snippet { hx::auto_detect_line_ending(snapshot_text()) } else { "\n" };
    for e in edits {
        if e.start < last { continue; }
        last = e.end;
        if e.additional >= 0 {
            let replacement = additional[e.additional].new_text;
            if replacement.len > limit - result.data.len { return; }
            edit(e.start, e.end, replacement);
            delta += replacement.len - (e.end - e.start);
            continue;
        }
        if e.start == primary { result.primary = index; }
        if is_snippet && render_at(text, e.start, pos, rendered, newline) {
            if rendered.text.len > limit - result.data.len { return; }
            if !add_stops(inserted, rendered, e.start + delta, limit) { failure = hx::EditFailure.Selection; return; }
            edit(e.start, e.end, rendered.text);
            delta += rendered.text.len - (e.end - e.start);
        } else {
            if rendered.overflow || text.len > limit - result.data.len { return; }
            if result.selections.len >= limit / 32 { failure = hx::EditFailure.Selection; return; }
            edit(e.start, e.end, text);
            delta += text.len - (e.end - e.start);
            if buffer.ranges.len == 0 { select(hx::point(e.end + delta)); }
        }
        index++;
    }
    if delta > limit - buffer.length { return; }
    if budget.bytes >= 0 {
        if delta > budget.bytes { return; }
        if 2 * (result.data.len - data_start) - delta > budget.history ||
           result.edits.len - edit_start > budget.edits || buffer.ranges.len > budget.selections {
            failure = hx::EditFailure.History;
            return;
        }
    }
    // Keep the original direction and extent. Word and path items map
    // every input selection. LSP first drops overlapping replacements.
    if inserted.stops.len == 0 && buffer.ranges.len > 0 {
        if buffer.ranges.len > limit / 32 - first { failure = hx::EditFailure.Selection; return; }
        var original: hx::Range[>..] = [];
        if row == 0 && ranges.len > 0 && ranges.len != buffer.ranges.len {
            let _ = completion_ranges(cursor, target, original, row, true, located);
        } else {
            original.append(buffer.ranges);
            result.primary = buffer.primary;
        }
        hx::map_ranges(snapshot_text(), result, original[..]);
        result.selections.append(original);
    }
    if inserted.stops.len > limit / 32 - result.selections.len ||
       (snippet::running(active) && (inserted.stops.len > limit / 48 - active.stops.len ||
        inserted.choices.len > limit - active.choices.len)) { failure = hx::EditFailure.Selection; return; }
    if inserted.stops.len > 0 { snippet::activate(inserted); }
    if budget.bytes >= 0 {
        var count = result.selections.len - first;
        for stop in inserted.stops {
            if stop.id != inserted.stops[0].id { break; }
            count++;
        }
        if count > budget.selections { failure = hx::EditFailure.History; return; }
    }
    failure = hx::EditFailure.None;
    snippet_state.pending = false;
    if inserted.stops.len > 0 {
        if snippet::running(active) {
            var changes: diff::Change[>..] = [];
            for change in result.edits {
                changes.push(diff::Change { change.start, change.end, change.a, change.b });
            }
            snippet::map_changes(active, buffer.length, changes, result.data);
        }
        snippet::insert_subsnippet(active, inserted);
        result.primary = snippet::initial_primary(inserted, result.primary);
        snippet::selections(active, result.selections, primary_forward());
        if !snippet::running(active) { snippet::clear(active); }
        else {
            snippet_state.version = buffer.version;
            snippet_state.pending = true;
            snippet_state.boundary = true;
        }
    }
}

fn apply_completion(item: json::WireNode?, cursor: i64, provider: i64 = -1,
                    budget: hx::EditBudget = hx::EditBudget {}) {
    let edit = lsp::completion_edit(document(), item, cursor, preferences.replace, completion_offsets(provider));
    insert_completion(cursor, edit.range, edit.text, edit.snippet, edit.located,
                      json::member(item, "additionalTextEdits"), 0, provider, budget);
}

fn local_completion(item: Item, label: const u8[:], budget: hx::EditBudget = hx::EditBudget {}) {
    insert_completion(item.index, hx::range(item.start, item.end), label, false, true, null, item.row, -1, budget);
}
