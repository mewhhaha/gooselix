// Completion providers and transactions shared by manual and automatic requests.
namespace svc;

import lsp.documents;
import lsp.path;
import lsp.filter;
import lsp.connections;
import lsp_types.completion;
import lsp_types.hover;

var word_completion = true;
var path_completion = true;
var word_minimum: i64 = 7;
var replace_completion = false;
var preview_completion = true;

fn completion_options(replace: bool, preview: bool) {
    replace_completion = replace;
    preview_completion = preview;
}

fn set_completion(allow_words: bool, allow_paths: bool = true, word_trigger: i64 = 7) {
    word_minimum = clamp(word_trigger, 1, 255);
    word_completion = allow_words;
    path_completion = allow_paths;
}

fn index_enabled(doc: OpenDocument) -> bool {
    if doc.words >= 0 { return doc.words == 1; }
    word_completion
}

fn words_enabled() -> bool {
    if foreground >= 0 { return index_enabled(documents[foreground]); }
    word_completion
}

fn paths_enabled() -> bool {
    if foreground >= 0 && documents[foreground].paths >= 0 { return documents[foreground].paths == 1; }
    path_completion
}

fn word_threshold() -> i64 {
    if foreground >= 0 && documents[foreground].trigger > 0 { return documents[foreground].trigger; }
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
    order: i64, sort_key: const u8[:],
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

fn word_items(items: LocalItems&, cursor: i64, auto: bool) {
    if !words_enabled() || (auto && !enough_words(buffer.text, cursor, word_threshold())) { return; }
    let edit = completion::word_edit(buffer.text, cursor);
    if edit.anchor >= cursor { return; }
    // Build on first use and update changed lines thereafter. Scratch buffers
    // have no stable URI and participate only for this lookup.
    for doc, i in documents { index_document_words(i, index_enabled(doc)); }
    if foreground < 0 { word_index::adjust(buffer.text, 1); }
    let full = lsp::find_completion_range(buffer.text, true, cursor);
    word_index::matches(buffer.text[edit.anchor..cursor]) { word =>
        if word != buffer.text[full.anchor..full.head] {
            local_item(items, word, edit.anchor, cursor);
        }
    };
    if foreground < 0 { word_index::adjust(buffer.text, -1); }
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
    let order = compare(a.sort_key, b.sort_key);
    if order != 0 { return order < 0; }
    a.order < b.order
}

fn completions(sources: const Response[:], cursor: i64, auto: bool) {
    cache_completions(sources, cursor, auto);
    render_completions(cursor, false);
    if menu.items.len == 0 && !auto { status("No completions available"); }
}

// -1 normal, -2 deprecated, otherwise an RGB swatch and an optional
// 0x1000000 deprecation flag. Keep the row order after fuzzy ranking.
fn completion_styles() -> const i64[:] { menu.styles[..] }

fn render_completions(cursor: i64, incremental: bool) {
    begin_menu("Completions", buffer.version, true);
    let prefix = hx::fragment(buffer.text, completion::word_edit(buffer.text, cursor));
    filter_text.clear();
    filter_text.append(prefix);
    filter_version = buffer.version;
    filter_cursor = cursor;
    let divisor = if incremental { 2 } else { 3 };
    var matcher = fuzzy::Matcher {};
    completion::prepare_filter(matcher, prefix);
    let cutoff = (7 + matcher.needle.len * 14) / 3;
    var candidates: Ranked[>..] = [];
    for &queue, priority in completion_queues {
        for item, i in svc_pool::view(completion_items, queue.items) {
            let raw = fuzzy::score(matcher, cached_field(queue, item.filter));
            if raw < 0 { continue; }
            let score = raw / divisor;
            candidates.push(Ranked { score, score <= cutoff, item.preselect, -priority, i,
                                     cached_field(queue, item.sort_key) });
        }
    }
    var local = LocalItems {};
    if paths_enabled() { path_items(local, cursor); }
    word_items(local, cursor, filter_auto);
    for entry, i in local.items {
        let raw = fuzzy::score(matcher, local.labels[entry.a..entry.b]);
        if raw < 0 { continue; }
        let score = raw / divisor;
        candidates.push(Ranked { score, score <= cutoff, false, 1, i, "" });
    }
    sort(candidates) { a, b => better_completion(a, b) };
    for ranked in candidates {
        if ranked.priority > 0 {
            let entry = local.items[ranked.order];
            let label = local.labels[entry.a..entry.b];
            add_item(label, entry, label);
            menu.styles.push(-1);
            format(result.menu, "\t", if entry.row == 1 { "word" } else { path_kind(entry.col) });
        } else {
            let queue .= completion_queues[-ranked.priority];
            let item = svc_pool::view(completion_items, queue.items)[ranked.order];
            let kind = lsp::completion_kind(item.kind);
            add_item(cached_field(queue, item.label), Item { kind: ItemKind.Completion,
                index: cursor, provider: queue.provider, .. }, cached_field(queue, item.encoded));
            menu.styles.push(item.style);
            if kind.len > 0 { format(result.menu, "\t", kind); }
        }
        if menu.items.len == 512 { break; }
    }
}

fn replace_incomplete(provider: i64, cursor: i64, value: json::Node?) {
    if !filter_active() || filter_version != buffer.version || filter_cursor != cursor { return; }
    for &queue in completion_queues {
        if queue.provider != provider || !queue.incomplete { continue; }
        reset_queue(queue);
        cache_response(queue, Response { provider, value }, cursor);
        render_completions(cursor, false);
        result.empty_menu = menu.items.len == 0;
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
        let request = rpc::request(c.wire, lsp_request::ResolveCompletionItem, menu.data[item.a..item.b], meta);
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
    if rpc::string(value, "label").len == 0 { return; }
    let at = menu.data.len;
    rpc::value(menu.data, value);
    menu.items[index].a = at;
    menu.items[index].b = menu.data.len;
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
    let value, err = json::parse(menu.data[item.a..item.b], parsed, decoded);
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

fn snippet_context(at: i64, index: i64) -> snippet::Context {
    let row = hx::line_number(buffer.text, at);
    let start = hx::line_start(buffer.text, at);
    let end = hx::line_end(buffer.text, at);
    var indent = start;
    while indent < at && (buffer.text[indent] == ' ' || buffer.text[indent] == '\t') { indent++; }
    let word = lsp::find_completion_range(buffer.text, true, at);
    return snippet::Context {
        path: buffer.path, workspace: buffer.cwd,
        current_word: hx::fragment(buffer.text, word), current_line: buffer.text[start..end],
        line_index: row, cursor_index: index,
        indent: buffer.text[start..indent], newline: hx::auto_detect_line_ending(buffer.text),
        spaces: buffer.spaces, tab_width: buffer.tab_width, at_newline: indent == at, ..
    };
}

fn placeholder_choices() {
    if !snippet::running(active) { return; }
    let s = active.stops[active.current];
    if s.choice_start >= s.choice_end { return; }
    begin_menu("Choices", -1, true);
    snippet::choices(active.choices[s.choice_start..s.choice_end]) { label =>
        add_item(label, Item { kind: ItemKind.Completion, row: 3, .. }, label);
    };
}

fn choose_placeholder(text: const u8[:]) {
    var ranges: hx::Range[>..] = [];
    snippet::selections(active, ranges);
    var offset = 0;
    for r in ranges {
        edit(r.anchor, r.head, text);
        offset += text.len - (r.head - r.anchor);
        select(hx::point(r.head + offset));
    }
}

struct Insertion {
    start: i64, end: i64, primary: bool,
    replacement: const u8[:],
}

fn completion_ranges(cursor: i64, target: hx::Range, out: hx::Range[>..]&, row: i64 = 0) {
    if row == 2 { path_ranges(cursor, target, out); return; }
    // WordEditContext computes each prefix independently. Translating an
    // equal suffix (as for an LSP TextEdit) leaves part of longer prefixes.
    if row == 1 && buffer.primary >= 0 && buffer.primary < buffer.ranges.len &&
       hx::cursor(buffer.text, buffer.ranges[buffer.primary]) == cursor {
        completion::word_edits(buffer.text, buffer.ranges, buffer.primary, out);
        return;
    }
    out.push(target);
    for r, i in buffer.ranges {
        if i == buffer.primary { continue; }
        let at = hx::cursor(buffer.text, r);
        let other = lsp::completion_range(buffer.text, cursor, target, replace_completion, at);
        if other.anchor <= target.head && target.anchor <= other.head { continue; }
        out.push(other);
    }
    sort(out) { a, b => a.anchor < b.anchor || (a.anchor == b.anchor && a.head < b.head) };
}

// Render only the primary insertions. Additional edits, e.g. importing a
// symbol, enter history and reach the server only after the user accepts.
fn render_preview(ranges: const hx::Range[:], text: const u8[:], is_snippet: bool, primary: i64,
                  out: u8[>..]&, edits: Edit[>..]&, selections: hx::Range[>..]&, select_stops: bool) -> i64 {
    var stops = snippet::Active {};
    var delta = 0;
    var primary_pos = primary;
    var selected = -1;
    var last = 0;
    for r in ranges {
        if r.anchor < last || r.head < r.anchor || r.head > buffer.text.len { continue; }
        let start = out.len;
        var rendered = snippet::Rendered {};
        if is_snippet && snippet::render(text, snippet_context(r.anchor, edits.len), rendered) {
            if select_stops { snippet::insert(stops, rendered, r.anchor + delta); }
            out.append(rendered.text);
        } else { out.append(text); }
        if r.anchor == primary { selected = edits.len; primary_pos = r.anchor + delta; }
        delta += (out.len - start) - (r.head - r.anchor);
        edits.push(Edit { r.anchor, r.head, start, out.len });
        last = r.head;
    }
    if selected >= 0 && stops.stops.len > 0 {
        snippet::activate(stops);
        snippet::selections(stops, selections);
        return snippet::primary(stops, primary_pos);
    }
    selected
}

fn completion_preview(index: i64, out: u8[>..]&, edits: Edit[>..]&, selections: hx::Range[>..]&,
                      select_stops: bool = true) -> i64 {
    if !preview_completion || index < 0 || index >= menu.items.len ||
       (menu.version >= 0 && menu.version != buffer.version) { return -1; }
    let item = menu.items[index];
    if item.kind != ItemKind.Completion { return -1; }
    let bytes = menu.data[item.a..item.b];
    var ranges: hx::Range[>..] = [];
    if item.row == 3 {
        snippet::selections(active, ranges);
        if ranges.len == 0 { return -1; }
        let primary = ranges[clamp(buffer.primary, 0, ranges.len - 1)].anchor;
        return render_preview(ranges, bytes, false, primary, out, edits, selections, select_stops);
    }
    if item.row != 0 {
        completion_ranges(item.index, hx::range(item.start, item.end), ranges, item.row);
        return render_preview(ranges, bytes, false, item.start, out, edits, selections, select_stops);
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
    completion_ranges(item.index, target, ranges);
    render_preview(ranges, text, rpc::integer(value, "insertTextFormat") == 2, target.anchor, out, edits,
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
                     extra: json::Node?, row: i64 = 0, provider: i64 = -1) {
    var ranges: hx::Range[>..] = [];
    completion_ranges(cursor, target, ranges, row);
    var edits: Insertion[>..] = [];
    for r in ranges { edits.push(Insertion { r.anchor, r.head, true, text }); }
    var additional: lsp::TextEdit[>..] = [];
    let _ = lsp::read_edits(extra, additional);
    for e in additional {
        let range = lsp::shifted_completion(e.range, completion_offsets(provider));
        let a = lsp::lsp_pos_to_pos(document(), range.start);
        let b = lsp::lsp_pos_to_pos(document(), range.end);
        if a < 0 || b < a || (a < target.head && target.anchor < b) { continue; }
        edits.push(Insertion { a, b, false, e.new_text });
    }
    sort(edits) { a, b => a.start < b.start || (a.start == b.start && a.end < b.end) };
    var delta = 0;
    var last = 0;
    var index = 0;
    var inserted = snippet::Active {};
    var primary_pos = cursor;
    placeholder_pending = false;
    for e in edits {
        if e.start < last { continue; }
        last = e.end;
        if !e.primary {
            edit(e.start, e.end, e.replacement);
            delta += e.replacement.len - (e.end - e.start);
            continue;
        }
        if e.start == target.anchor {
            result.primary = index;
            primary_pos = e.start + delta;
        }
        var rendered = snippet::Rendered {};
        if is_snippet && snippet::render(e.replacement, snippet_context(e.start, index), rendered) {
            snippet::insert(inserted, rendered, e.start + delta);
            edit(e.start, e.end, rendered.text);
            delta += rendered.text.len - (e.end - e.start);
        } else {
            edit(e.start, e.end, e.replacement);
            delta += e.replacement.len - (e.end - e.start);
            select(hx::point(e.end + delta));
        }
        index++;
    }
    if inserted.stops.len > 0 {
        snippet::activate(inserted);
        if snippet::running(active) {
            var changes: diff::Change[>..] = [];
            for change in result.edits {
                changes.push(diff::Change { change.start, change.end, change.a, change.b });
            }
            snippet::map_changes(active, changes);
        }
        snippet::insert_subsnippet(active, inserted);
        result.primary = snippet::primary(active, primary_pos);
        snippet::selections(active, result.selections);
        if !snippet::running(active) { snippet::clear(active); }
        else {
            inserted_version = buffer.version;
            placeholder_pending = true;
            placeholder_choices();
        }
    }
}

fn apply_completion(item: json::Node?, cursor: i64, provider: i64 = -1) {
    let target, text = lsp::completion_edit(document(), item, cursor, replace_completion, completion_offsets(provider));
    insert_completion(cursor, target, text, rpc::integer(item, "insertTextFormat") == 2,
                      json::member(item, "additionalTextEdits"), 0, provider);
}

fn local_completion(item: Item, label: const u8[:]) {
    if item.row == 3 { choose_placeholder(label); return; }
    insert_completion(item.index, hx::range(item.start, item.end), label, false, null, item.row);
}
