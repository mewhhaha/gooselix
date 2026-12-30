// Completion providers and transactions shared by manual and automatic requests.
namespace svc;

import stdx.cpu;
import lsp.documents;
import lsp.position_cache;
import lsp.path;
import lsp.filter;
import lsp.connections;
import lsp_types.completion;
import lsp_types.hover;

var word_options: u8[>..] = [];
var have_word_options = false;
var partial_words = false;
var word_pattern: u8[>..] = [];
var word_incremental = false;
var path_completion = true;
var word_minimum: i64 = 7;
var replace_completion = false;
var preview_completion = true;

fn completion_options(replace: bool, preview: bool) {
    replace_completion = replace;
    preview_completion = preview;
}

fn set_completion(allow_words: bool, allow_paths: bool = true, word_trigger: i64 = 7, asynchronous: bool = false) {
    if background_words != asynchronous || word_completion != allow_words { publish_words(); }
    background_words = asynchronous;
    word_minimum = clamp(word_trigger, 1, 255);
    word_completion = allow_words;
    path_completion = allow_paths;
}

fn words_enabled() -> bool {
    let source = word_document();
    if source >= 0 { return index_enabled(documents[source]); }
    word_completion
}

fn paths_enabled() -> bool {
    let source = word_document();
    if source >= 0 && documents[source].paths >= 0 { return documents[source].paths == 1; }
    path_completion
}

fn word_threshold() -> i64 {
    let source = word_document();
    if source >= 0 && documents[source].trigger > 0 { return documents[source].trigger; }
    word_minimum
}

fn enough_words(text: const u8[:], cursor: i64, needed: i64) -> bool {
    var p = cursor;
    var n = 0;
    while p > 0 && n < needed {
        p = hx::prev_grapheme(text, p);
        if !hx::char_is_word(hx::char_at(text, p)) { break; }
        n++;
    }
    n >= needed
}

struct Ranked {
    score: i64, weak: bool, preselect: bool, priority: i64,
    order: i64,
}

root struct LocalItems {
    items: Item[>..] = [],
    labels: u8[>..] = [],
}

fn local_item(items: LocalItems&, label: const u8[:], start: i64, cursor: i64, mode: i64 = 0) {
    let a = items.labels.len;
    items.labels.append(label);
    items.items.push(Item {
        kind: ItemKind.Completion, a: a, b: items.labels.len, start: start, end: cursor,
        row: if mode == 0 { 1 } else { 2 }, col: mode, index: cursor, ..
    });
}

// The parent retains membership flags while the worker owns the dictionary.
// After cancellation or a dropped update, rebuild from the next snapshots.
fn stop_word_index(wait: bool = false) {
    if word_work::active() || word_work::invalid {
        for &doc in documents { doc.indexed = false; }
        word_index::clear();
    }
    word_work::stop(wait);
}

fn words_pending() -> bool { word_work::pending > 0 || word_work::exited.len > 0 }
fn awaiting_words() -> bool { word_work::pending > 0 }
fn cancel_word_request() { word_work::cancel(); }

fn prepare_word_index() -> bool {
    let source = word_document();
    expire_words(rpc::now());
    if word_work::invalid || (!background_words && word_work::active()) { stop_word_index(); }
    if word_work::active() {
        for doc, i in documents { index_document_words(i, index_enabled(doc)); }
        if !word_work::invalid { return true; }
        stop_word_index();
    }
    var bytes = if source < 0 { snapshot_text().len } else { 0 };
    for doc, i in documents {
        if doc.version >= 0 && index_enabled(doc) {
            bytes += if i == source { snapshot_text().len } else { doc.text.b-doc.text.a };
        }
    }
    if background_words && bytes >= 256*1024 {
        // A 1 MiB snapshot holds roughly the fork's parallel threshold
        // of 32,768 ordinary labels at 32 bytes per candidate.
        let count = if bytes >= 1024*1024 { cpu::workers(cpu::parallelism()) } else { 1 };
        let started = word_work::start(count) {
            word_index::clear();
            for doc, i in documents {
                if doc.version < 0 || !index_enabled(doc) { continue; }
                if i == source { word_index::adjust(snapshot_text(),1); }
                else { word_index::adjust(stored(doc.text),1); }
                word_delay::rewind(i);
            }
            if source < 0 { word_index::adjust(snapshot_text(),1); word_delay::rewind(-1); }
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

fn word_items(items: LocalItems&, cursor: i64, auto: bool, divisor: i64) {
    let source = word_document();
    if !words_enabled() { return; }
    let edit = completion::word_edit(snapshot_text(), cursor);
    if edit.anchor >= cursor { return; }
    // Complete word responses are filtered locally as additional characters
    // are typed, just like complete lists returned by a language server.
    let query = snapshot_text()[edit.anchor..cursor];
    if have_word_options {
        for label in split(word_options,0) {
            if label.len > 0 { local_item(items,label,edit.anchor,cursor); }
        }
        if !partial_words || query == word_pattern { return; }
        // The visible page alone cannot rule out a better match. Show
        // its matches while the worker ranks the full dictionary again.
        if word_work::active() {
            word_incremental = divisor == 2;
            if word_work::request(query,divisor) { return; }
        }
        have_word_options = false;
        while items.items.len > 0 && items.items[items.items.len-1].row == 1 { items.items.pop(); }
    }
    if auto && !enough_words(snapshot_text(), cursor, word_threshold()) { return; }
    if prepare_word_index() {
        word_incremental = divisor == 2;
        if word_work::request(query,divisor) || !word_work::invalid { return; }
        stop_word_index();
        for doc, i in documents { index_document_words(i, index_enabled(doc)); }
    }
    if source < 0 { word_index::adjust(snapshot_text(),1); word_delay::rewind(-1); }
    word_index::suggestions(query,divisor) { word =>
        local_item(items, word, edit.anchor, cursor);
    };
    if source < 0 { word_delay::replay(-1); word_index::adjust(snapshot_text(),-1); }
}

fn poll_words() {
    if !word_work::receive() { return; }
    if filter_version != buffer.version || menu.version != filter_version || filter_cursor != focus_cursor ||
       (menu.items.len > 0 && menu.items[0].kind != ItemKind.Completion) { return; }
    word_options.clear();
    word_options.append(word_work::answer);
    word_pattern.clear();
    word_pattern.append(filter_text);
    var n = 0;
    for byte in word_options { if byte == 0 { n++; } }
    partial_words = n == 512;
    have_word_options = true;
    render_completions(filter_cursor,word_incremental);
}

fn path_items(items: LocalItems&, cursor: i64) {
    var full: u8[>..] = [];
    var file: u8[>..] = [];
    let start = path_at_cursor(cursor, full, file);
    if start < 0 { return; }
    var names: u8[>..] = [];
    if !list_dir(full, names) { return; }
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, file);
    for entry in split(names, '\n') {
        if entry.len == 0 || fuzzy::score(matcher, entry) < 0 { continue; }
        var absolute: u8[>..] = [];
        path::join(full, entry, absolute);
        let meta = path::metadata(absolute, false);
        if meta.exists { local_item(items, entry, start, cursor, meta.mode); }
        if items.items.len >= 512 { break; }
    }
}

fn complete(items: json::Node?, cursor: i64, auto: bool = false, provider: i64 = 0) {
    let source = [Response { provider, items }];
    completions(source, cursor, auto);
}

// The fork sorts each server's response by sortText before scoring. The
// menu then orders strong matches first, followed by preselected entries,
// signed provider priority, match score and original list position.
fn better_completion(a: Ranked, b: Ranked) -> bool {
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
    for item, i in candidates {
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
    fn bucket(item: Ranked) -> i64 {
        let group = (if item.weak { 2 } else { 0 }) + (if item.preselect { 0 } else { 1 });
        let provider = providers - 2 + item.priority;
        return (group * providers + provider) * span + span - item.score - 1;
    }
    var starts: u32[>..] = [];
    starts.resize(size, 0);
    for item in candidates { starts[bucket(item)]++; }
    var prior: u32 = 0;
    for &offset in starts {
        let n = offset;
        offset = prior;
        prior += n;
    }
    output.resize(count, 0);
    for item, i in candidates {
        let at = bucket(item);
        output[starts[at]] = i as u32;
        starts[at]++;
    }
}

fn completions(sources: const Response[:], cursor: i64, auto: bool) {
    cache_completions(sources, cursor, auto);
    show_completions(cursor, auto);
}

fn show_completions(cursor: i64, auto: bool) {
    cancel_word_request();
    have_word_options = false;
    word_options.clear();
    render_completions(cursor, false);
    if !background_words && menu.items.len == 0 && !auto { status("No completions available"); }
}

// -1 normal, -2 deprecated, otherwise an RGB swatch and an optional
// 0x1000000 deprecation flag. Keep the row order after fuzzy ranking.
fn completion_styles() -> const i64[:] { menu.styles[..] }

fn render_completions(cursor: i64, incremental: bool) {
    begin_menu("Completions", buffer.version, true);
    local_columns = [0;2];
    let prefix = hx::fragment(snapshot_text(), completion::word_edit(snapshot_text(), cursor));
    filter_text.clear();
    filter_text.append(prefix);
    filter_version = buffer.version;
    filter_cursor = cursor;
    let divisor = if incremental { 2 } else { 3 };
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, prefix);
    let cutoff = (7 + matcher.needle.len * 14) / 3;
    var candidates: Ranked[>..] = [];
    // Start in provider priority order. A common prefix produces
    // many equal scores, so the already-sorted fast path applies.
    for offset in completion_queues.len {
        let priority = completion_queues.len - 1 - offset;
        let queue .= completion_queues[priority];
        let have_scores = queue.score_version == buffer.version && queue.score_cursor == cursor;
        let data = svc_pool::view(completion_data, queue.data);
        let lines = svc_pool::view(completion_rows, queue.rows);
        for &item, i in svc_pool::view(completion_items, queue.items) {
            if incremental && item.score == -1 { continue; }
            if !have_scores || item.score == -2 {
                let label = if lines.len > 0 && item.display.b > item.display.a && item.label == item.filter {
                    lines[item.display.a..item.display.a + item.label.b - item.label.a]
                } else { data[item.filter.a..item.filter.b] };
                item.score = fuzzy::score(matcher, label);
            }
            if item.score < 0 { continue; }
            let score = item.score / divisor;
            candidates.push(Ranked { score, score <= cutoff, item.preselect, -priority, i });
        }
        queue.score_version = buffer.version;
        queue.score_cursor = cursor;
    }
    var local = LocalItems {};
    if paths_enabled() { path_items(local, cursor); }
    word_items(local, cursor, filter_auto, divisor);
    for entry, i in local.items {
        let raw = fuzzy::score(matcher, local.labels[entry.a..entry.b]);
        if raw < 0 { continue; }
        let score = raw / divisor;
        candidates.push(Ranked { score, score <= cutoff, false, 1, i });
    }
    var matches: u32[>..] = [];
    order_matches(candidates, matches);
    for index in candidates.len {
        let ranked = candidates[if matches.len == 0 { index } else { matches[index] as i64 }];
        if ranked.priority > 0 {
            let entry = local.items[ranked.order];
            let label = local.labels[entry.a..entry.b];
            add_item(label, entry, label);
            menu.styles.push(-1);
            let kind = if entry.row == 1 { "word" } else { path_kind(entry.col) };
            measure_local(result.menu[result.menu.len - label.len..], kind);
            format(result.menu, "\t", kind);
        } else {
            let queue .= completion_queues[-ranked.priority];
            let item = svc_pool::view(completion_items, queue.items)[ranked.order];
            let choice = Item { kind: ItemKind.Completion, index: cursor, provider: queue.provider,
                               completion_queue: -ranked.priority, completion_option: ranked.order,
                               resolved: item.resolved, .. };
            if queue.rows.len > 0 && item.display.b > item.display.a {
                if menu.items.len > 0 { result.menu.push('\n'); }
                result.menu.append(svc_pool::view(completion_rows, queue.rows)[item.display.a..item.display.b]);
                menu.items.push(choice);
            } else {
                add_item(cached_field(queue, item.label), choice);
                let kind = lsp::completion_kind(item.kind);
                if kind.len > 0 { format(result.menu, "\t", kind); }
            }
            menu.styles.push(item.style);
        }
    }
    if menu.items.len > 0 { event::request_redraw(redraw); }
}

fn replace_incomplete(provider: i64, cursor: i64, value: json::Node?) {
    if !filter_active() || filter_version != buffer.version || filter_cursor != cursor { return; }
    for &queue in completion_queues {
        if queue.provider != provider || !queue.incomplete { continue; }
        reset_queue(queue);
        if !cache_response(queue, Response { provider, value }, cursor) { reset_queue(queue); }
        render_completions(cursor, false);
        result.empty_menu = menu.items.len == 0 && !awaiting_words();
        return;
    }
}

// Fetch lazy documentation via completionItem/resolve. Keep one in-flight preview per server, and
// promote the same request if the user accepts before it returns.
fn preview_resolution(index: i64, item: Item) {
    if item.resolved || item.pending > 0 { return; }
    for c in connections {
        if c.client.id != item.provider || !c.client.initialized || !c.client.resolve_completion { continue; }
        var i = 0;
        while i < c.wire.pending.len {
            let r = rpc::pending(c.wire)[i];
            if r.method != lsp_request::ResolveCompletionItem || r.context <= 0 { i++; continue; }
            let old = r.context - 1;
            if old < menu.items.len && menu.items[old].pending == r.id { menu.items[old].pending = 0; }
            let _ = rpc::cancel(c.wire, r.id);
        }
        let meta = rpc::Request { cursor: item.index, version: buffer.version, context: index + 1, .. };
        let request = rpc::request(c.wire, lsp_request::ResolveCompletionItem, completion_payload(item), meta);
        if request > 0 { menu.items[index].pending = request; }
        else { menu.items[index].resolved = true; }
        return;
    }
}

fn resolved_preview(c: Connection, r: rpc::Request, value: json::Node?) {
    let index = r.context - 1;
    if index < 0 || index >= menu.items.len || menu.version != r.version { return; }
    let old = menu.items[index];
    if old.pending != r.id || old.provider != c.client.id { return; }
    menu.items[index].pending = 0;
    menu.items[index].resolved = true;
    if old.completion_queue < 0 || old.completion_queue >= completion_queues.len { return; }
    let queue .= completion_queues[old.completion_queue];
    let options = svc_pool::view(completion_items,queue.items);
    if old.completion_option < 0 || old.completion_option >= options.len { return; }
    let option .= options[old.completion_option];
    option.resolved = true;
    let label = rpc::string(value,"label");
    if label.len == 0 { return; }
    // Menu::replace_option preserves the selection and match order. A
    // resolved color or deprecation tag can change the visible item even
    // when the server keeps its label. Only send a changed row to the UI.
    var data: u8[>..] = [];
    let next = cache_option(data,value,label,queue.data.len,true);
    let changed = next.kind != option.kind || cached_field(queue,option.label) != label;
    if changed || (next.style >= 0) != (option.style >= 0) { completion_options_revision += 1; }
    if !svc_pool::reserve(completion_data, queue.data, queue.data.len + data.len, unix::document_limit()) { return; }
    svc_pool::append(completion_data,queue.data,data);
    option = next;
    menu.styles[index] = next.style;
    if changed {
        menu.revision += 1;
        result.completion = true;
        result.completion_row = index;
        result.menu.clear();
        append_label(label);
        let kind = lsp::completion_kind(next.kind);
        if kind.len > 0 { format(result.menu,"\t",kind); }
    }
    event::request_redraw(redraw);
}

// Paths carry cached mode bits. Words and placeholder choices have no docs.
fn completion_documentation(index: i64, out: u8[>..]&) -> bool {
    if index < 0 || index >= menu.items.len || menu.version != buffer.version { return false; }
    let item = menu.items[index];
    if item.kind != ItemKind.Completion { return false; }
    if item.row == 2 { return path_documentation(item, menu.data[item.a..item.b], out); }
    if item.row != 0 { return false; }
    preview_resolution(index, item);
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let value, err = json::parse(completion_payload(item), parsed, decoded);
    if err.len > 0 { return false; }
    let detail = rpc::string(value, "detail");
    let start = out.len;
    if detail.len > 0 {
        format(out, "\x60\x60\x60", buffer.language, "\n", detail, "\n\x60\x60\x60");
    }
    let doc .= json::member(value, "documentation");
    if rpc::nonnull(doc) {
        if out.len > start { out.append("\n\n"); }
        lsp::markup(doc, out);
    }
    out.len > start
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
        while pos.content < pos.end && (snapshot_text()[pos.content] == ' ' || snapshot_text()[pos.content] == '\t') {
            pos.content++;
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

fn completion_ranges(cursor: i64, target: hx::Range, out: hx::Range[>..]&, row: i64 = 0) -> i64 {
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
    // Keep document order, allow touching intervals, and retain the prior
    // cursor if a preceding replacement has already consumed the primary.
    var primary = target.anchor;
    var last = 0;
    for r, i in buffer.ranges {
        let at = hx::cursor(snapshot_text(), r);
        let candidate = if i == buffer.primary { target } else {
            lsp::completion_range(snapshot_text(), cursor, target, replace_completion, at)
        };
        if candidate.anchor < last {
            if i == buffer.primary && out.len > 0 { primary = out[out.len - 1].anchor; }
            continue;
        }
        out.push(candidate);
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
        if r.anchor < last || r.head < r.anchor || r.head > snapshot_text().len { continue; }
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
    if selected < 0 || delta > limit - snapshot_text().len || stops.stops.len > limit / 32 - selections.len {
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
    if !preview_completion || index < 0 || index >= menu.items.len ||
       (menu.version >= 0 && menu.version != buffer.version) { return -1; }
    let item = menu.items[index];
    if item.kind != ItemKind.Completion { return -1; }
    let bytes = completion_payload(item, index);
    var ranges: hx::Range[>..] = [];
    if item.row != 0 {
        let primary = completion_ranges(item.index, hx::range(item.start, item.end), ranges, item.row);
        return render_preview(ranges, bytes, false, primary, out, edits, selections, select_stops);
    }
    var parsed: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let value, err = json::parse(bytes, parsed, decoded);
    if err.len > 0 { return -1; }
    var doc = document();
    for c in connections {
        if c.client.id == item.provider && c.client.initialized { doc.encoding = c.client.encoding; break; }
    }
    let target, text = lsp::completion_edit(doc, value, item.index, replace_completion, completion_offsets(item.provider));
    let primary = completion_ranges(item.index, target, ranges);
    render_preview(ranges, text, rpc::integer(value, "insertTextFormat") == 2, primary, out, edits,
                   selections, select_stops)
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

fn insert_completion(cursor: i64, target: hx::Range, text: const u8[:], is_snippet: bool,
                     extra: json::Node?, row: i64 = 0, provider: i64 = -1,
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
    let primary = completion_ranges(cursor, target, ranges, row);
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
            select(hx::point(e.end + delta));
        }
        index++;
    }
    if delta > limit - snapshot_text().len { return; }
    if budget.bytes >= 0 {
        if delta > budget.bytes { return; }
        if 2 * (result.data.len - data_start) - delta > budget.history ||
           result.edits.len - edit_start > budget.edits || buffer.ranges.len > budget.selections {
            failure = hx::EditFailure.History;
            return;
        }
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
    placeholder_pending = false;
    if inserted.stops.len > 0 {
        if snippet::running(active) {
            var changes: diff::Change[>..] = [];
            for change in result.edits {
                changes.push(diff::Change { change.start, change.end, change.a, change.b });
            }
            snippet::map_changes(active, snapshot_text(), changes, result.data);
        }
        snippet::insert_subsnippet(active, inserted);
        result.primary = snippet::initial_primary(inserted, result.primary);
        snippet::selections(active, result.selections, primary_forward());
        if !snippet::running(active) { snippet::clear(active); }
        else {
            inserted_version = buffer.version;
            placeholder_pending = true;
            snippet_boundary = true;
        }
    }
}

fn apply_completion(item: json::Node?, cursor: i64, provider: i64 = -1,
                    budget: hx::EditBudget = hx::EditBudget {}) {
    let target, text = lsp::completion_edit(document(), item, cursor, replace_completion, completion_offsets(provider));
    insert_completion(cursor, target, text, rpc::integer(item, "insertTextFormat") == 2,
                      json::member(item, "additionalTextEdits"), 0, provider, budget);
}

fn local_completion(item: Item, label: const u8[:], budget: hx::EditBudget = hx::EditBudget {}) {
    insert_completion(item.index, hx::range(item.start, item.end), label, false, null, item.row, -1, budget);
}
