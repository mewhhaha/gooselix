// Completion providers and transactions shared by manual and automatic requests.
namespace svc;

import lsp.documents;
import lsp_types.completion;

var word_completion = true;
var path_completion = true;
var word_minimum: i64 = 7;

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

fn word_items(cursor: i64, auto: bool) {
    if !words_enabled() || (auto && !enough_words(buffer.text, cursor, word_threshold())) { return; }
    let edit = completion::word_edit(buffer.text, cursor);
    if edit.anchor >= cursor { return; }
    // Build on first use and update changed lines thereafter. Scratch buffers
    // have no stable URI and participate only for this lookup.
    for doc, i in documents { index_document_words(i, index_enabled(doc)); }
    if foreground < 0 { word_index::adjust(buffer.text, 1); }
    word_index::matches(buffer.text[edit.anchor..cursor]) { word =>
        if menu.items.len < 512 {
            local_item(completion::CompletionItem {
                provider: completion::Provider.Word, label: word, start: edit.anchor, end: cursor, ..
            }, cursor);
        }
    };
    if foreground < 0 { word_index::adjust(buffer.text, -1); }
}

fn local_item(item: completion::CompletionItem, cursor: i64) {
    add_item(item.label, Item {
        kind: ItemKind.Completion, start: item.start, end: item.end, index: cursor,
        row: if item.provider == completion::Provider.Word { 1 } else { 2 }, ..
    }, item.label);
}

fn path_items(cursor: i64) {
    let source = completion::path_prefix(buffer.text, cursor);
    if find(source, "/") < 0 { return; }
    let size = completion::source_filename_len(source);
    var raw: u8[>..] = [];
    if starts_with(source, "file://") {
        if !lsp::decode_uri(source, raw) { return; }
    } else { path::expand_tilde(source, raw); }
    let file = path::basename(raw);
    let dir = raw[..raw.len - file.len];
    var full: u8[>..] = [];
    path::join(if buffer.path.len > 0 { path::parent(buffer.path) } else { buffer.cwd[..] }, dir, full);
    var names: u8[>..] = [];
    if !list_dir(full, names) { return; }
    for entry in split(names, '\n') {
        if entry.len == 0 || completion::score(entry, file) < 0 { continue; }
        if entry[0] == '.' && (file.len == 0 || file[0] != '.') { continue; }
        var absolute: u8[>..] = [];
        path::join(full, entry, absolute);
        var label: u8[>..] = [];
        label.append(entry);
        if is_dir(absolute) { label.push('/'); }
        local_item(completion::CompletionItem {
            provider: completion::Provider.Path, label: label, start: cursor - size, end: cursor, ..
        }, cursor);
        if menu.items.len >= 512 { break; }
    }
}

struct Response { provider: i64, value: json::Node? }
struct Ranked { score: i64, order: i64, provider: i64, item: json::Node? }

fn complete(items: json::Node?, cursor: i64, auto: bool = false, provider: i64 = 0) {
    let source = [Response { provider, items }];
    completions(source, cursor, auto);
}

fn completions(sources: const Response[:], cursor: i64, auto: bool) {
    begin_menu("Completions", buffer.version, true);
    let prefix = hx::fragment(buffer.text, completion::word_edit(buffer.text, cursor));
    var candidates: Ranked[>..] = [];
    for source in sources {
        let items .= source.value;
        let list .= if rpc::array(items) { items } else { json::member(items, "items") };
        var item .= rpc::first(list);
        while item {
            let label = rpc::string(item, "label");
            let filter = rpc::string(item, "filterText");
            let rank = completion::score(if filter.len > 0 { filter } else { label }, prefix);
            if label.len > 0 && rank >= 0 {
                candidates.push(Ranked { rank, candidates.len, source.provider, item });
            }
            item .= item.next;
        }
    }
    sort(candidates) { a, b => a.score > b.score || (a.score == b.score && a.order < b.order) };
    for ranked in candidates {
        let label = rpc::string(ranked.item, "label");
        let kind = lsp::completion_kind(rpc::integer(ranked.item, "kind"));
        var display: u8[>..] = [];
        display.append(label);
        if kind.len > 0 { format(display, "  ", kind); }
        var encoded: u8[>..] = [];
        rpc::value(encoded, ranked.item);
        add_item(display, Item { kind: ItemKind.Completion, index: cursor, provider: ranked.provider, .. }, encoded);
        if menu.items.len == 512 { break; }
    }
    if paths_enabled() && menu.items.len < 512 { path_items(cursor); }
    if menu.items.len < 512 { word_items(cursor, auto); }
    if menu.items.len == 0 && !auto { status("No completions available"); }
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

fn insert_completion(cursor: i64, target: hx::Range, text: const u8[:], is_snippet: bool,
                     extra: json::Node?) {
    var edits: Insertion[>..] = [];
    edits.push(Insertion { target.anchor, target.head, true, text });
    for r, i in buffer.ranges {
        if i == buffer.primary { continue; }
        let at = hx::cursor(buffer.text, r);
        let other = lsp::completion_range(buffer.text, cursor, target, false, at);
        if other.anchor <= target.head && target.anchor <= other.head { continue; }
        edits.push(Insertion { other.anchor, other.head, true, text });
    }
    var additional: lsp::TextEdit[>..] = [];
    let _ = lsp::read_edits(extra, additional);
    for e in additional {
        let a = lsp::lsp_pos_to_pos(document(), e.range.start);
        let b = lsp::lsp_pos_to_pos(document(), e.range.end);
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

fn apply_completion(item: json::Node?, cursor: i64) {
    let target, text = lsp::completion_edit(document(), item, cursor, false);
    insert_completion(cursor, target, text, rpc::integer(item, "insertTextFormat") == 2,
                      json::member(item, "additionalTextEdits"));
}

fn local_completion(item: Item, label: const u8[:]) {
    if item.row == 3 { choose_placeholder(label); return; }
    insert_completion(item.index, hx::range(item.start, item.end), label, false, null);
}
