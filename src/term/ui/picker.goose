// Port of helix-term/src/ui/picker.rs. Filtering stays in the picker model.
// The renderer receives the already matched rows plus the unfiltered count.
namespace tui;
import binary;
import std;
import stdx.named;
import stdx.path;
import core.line_ending;
import tui.layout;
import tui.widgets.table;
import tui.widgets.borders;
import term.ui.overlay;
import term.ui.prompt;
import term.ui.line;
import term.ui.preview;
import term.ui.picker_query;
import term.ui.picker.row_cache;
import term.ui.document;
import term.ui.text_decorations;
import term.ui.syntax;
import view.document;
import core.syntax;
import core.indent;
import core.syntax.transport;
import core.chars;
import core.fuzzy;
import core.graphemes;
import core.selection;

fn tabular(table: pick::Table) -> bool {
    table == pick::Table.Buffers || table == pick::Table.Jumps || pick::service_columns(table)
}

// Borders, query, separator and column headings surround the rows.
fn picker_page(area: Rect, table: pick::Table) -> i64 {
    let headed = table == pick::Table.Search || (tabular(table) && pick::columns(table).len > 1);
    max(0, area.height - (if headed { 5 } else { 4 }))
}

fn path_header(f: Frame&, a: Rect, query: const u8[:], cursor: i64) {
    if area(a) == 0 { return; }
    var contents: u8[>..] = [];
    var path: u8[>..] = [];
    let active = pick::global_query(query, contents, path, cursor);
    let row = rect(a.x, a.y, a.width, 1);
    let style = themed(f, "ui.picker.header");
    fill(f, row, style);
    let column = if active { "ui.picker.header.column.active" } else { "ui.picker.header.column" };
    table_row(f, clip_left(row, 3), "path", [4], patch(style, get_style(f.theme, column)), RowLook { truncate_start: true, .. });
}

fn render_picker(f: Frame&, a: Rect, table: pick::Table, query: const u8[:],
                 items: const u8[:], selected: i64, total: i64, cursor: i64, matched: i64,
                 running: bool, path_query: const u8[:],
                 suggestion: const u8[:], kind: CursorShape, selected_byte: i64) {
    let tabular = tabular(table);
    let global_search = table == pick::Table.Search;
    let paths = global_search || table == pick::Table.Files;
    let list = bordered(f, a, "", f.background, f.background);
    let n = if matched >= 0 { matched } else if items.len == 0 { 0 }
            else { hx::line_count(items) - (if ends_with(items, "\n") { 1 } else { 0 }) };
    var count: u8[>..] = [];
    if running { count.append("(running) "); }
    format(count, n, "/", max(n, total));
    // The input and its count keep their row even in a box too short to
    // hold them, where they cover the lower border or the status line.
    let input = rect(min(list.x+1, right(list)), list.y, max(0, list.width-1), 1);
    prompt_line(f, clip_right(input, count.len+1), "", query, if cursor < 0 { query.len } else { cursor },
                f.base, suggestion, false, kind);
    let _ = set_string(f, max(0, right(input)-count.len-1), input.y, count, min(count.len, input.width),
                       get_style(f.theme, "ui.text"), true);
    let separator = get_style(f.theme, "ui.background.separator");
    for x in list.x..right(list) {
        put(f, x, list.y+1, PLAIN.horizontal, 1, patch(cell_at(f, x, list.y+1).style, separator));
    }
    if global_search { path_header(f, clip_top(list, 2), query, cursor); }
    let body = clip_top(list, if global_search || (tabular && pick::columns(table).len > 1) { 3 } else { 2 });
    // Page matching remains O(visible rows) even with a very large file
    // list. Retain the absolute offset for mouse activation.
    let offset = list_bounds(f, body, n, selected, true);
    f.picker_visible = true;
    // A box with room for nothing else still shows the column headings.
    let headed = tabular && body.y > list.y+2 && area(clip_top(list, 2)) > 0;
    if area(body) == 0 && !headed { return; }
    fill(f, body, f.base);
    var rows: TextLine[>..] = [];
    var p = line::row_start(items, offset, n, selected, selected_byte);
    while p < items.len && rows.len < body.height {
        let end = hx::line_end(items, p);
        rows.push(TextLine { start: p, end: end, .. });
        p = hx::next_grapheme(items, end);
    }
    if tabular {
        prepare_rows(f.picker_rows, table, query, pick::column_paths(table), rows.len, pick::columns(table).len);
        column_page(f, body, table, items, rows, selected, query, cursor);
    } else {
        f.picker_columns.clear();
        var path: u8[>..] = [];
        if paths && !global_search { pick::file_query(query, path); }
        let needle = if global_search { path_query } else if paths { path[..] } else { query };
        prepare_rows(f.picker_rows, table, needle, paths, rows.len);
        table_page(f, body, items, rows, selected, needle, true,
                   if global_search { PathStyle.Location } else if paths { PathStyle.Path } else { PathStyle.Plain }, true);
    }
}

fn directory_preview(f: Frame&, area: Rect, text: const u8[:]) {
    let truncated = area.height > 1 && ends_with(text, pick::TRUNCATED_DIRECTORY_PREVIEW);
    let height = area.height - (if truncated { 1 } else { 0 });
    var pos = 0;
    for i in height {
        if pos >= text.len { break; }
        let end = hx::line_end(text, pos);
        let name = text[pos..end];
        if name == pick::TRUNCATED_DIRECTORY_PREVIEW { break; }
        let style = if ends_with(name, "/") { themed(f, "ui.text.directory") } else { f.base };
        let _ = set_string(f, area.x, area.y+i, name, area.width, style, false, true);
        pos = hx::next_grapheme(text, end);
    }
    if truncated {
        let _ = set_string(f, area.x, bottom(area)-1, pick::TRUNCATED_DIRECTORY_PREVIEW,
                           area.width, f.base);
    }
}

fn preview_message(f: Frame&, a: Rect, text: const u8[:]) {
    let x = a.x+max(0, a.width-text.len)/2;
    let _ = set_string(f, x, a.y+a.height/2, text, a.width, f.base);
}

// Resolve the worker's highlight names against the current theme. Keep
// bracket nesting independent of a palette's size during theme previews.
fn preview_styles(f: Frame&, slot: i64, first: i64, past: i64, opts: const Options&) -> bool {
    if !opts.syntax { return true; }
    let entry .= pick::previews[slot];
    let info = entry.syntax;
    if !info.parsed || info.first > first || info.past < past || info.rainbow != opts.rainbow_brackets {
        return false;
    }
    ensure_syntax_generation(f);
    let revision = ts::PREVIEW_REVISION_BASE+entry.serial;
    if cached_highlights(f.native_cache, revision, PICKER_LANGUAGE, first, past, info.rainbow, f.syntax_spans) {
        return true;
    }
    let packet = pick::preview_bytes.items[entry.end..entry.mark_end];
    var rainbow: u8[>..] = [];
    var p = 0;
    while p+9 <= packet.len {
        let a: i64 = binary::u32le(packet, p);
        let b: i64 = binary::u32le(packet, p+4);
        let n = packet[p+8] as i64;
        p += 9;
        if n > 96 || n > packet.len-p { break; }
        let name = packet[p..p+n];
        p += n;
        if a >= past || b <= first { continue; }
        if starts_with(name, "rainbow.") {
            if f.theme.rainbow_length <= 0 { continue; }
            var depth = 0;
            for c in name[8..] { depth = (depth*10+c-'0')%f.theme.rainbow_length; }
            rainbow.clear();
            format(rainbow, "rainbow.", depth);
            token_style(f, a, b, rainbow);
        } else { token_style(f, a, b, name); }
    }
    sort(f.syntax_spans) { a, b => a.start < b.start };
    cache_highlights(f.native_cache, revision, PICKER_LANGUAGE, first, past, info.rainbow, f.syntax_spans);
    true
}

fn disk_preview_options(opts: Options&, path: const u8[:], text: const u8[:], data: const u8[:] = "") {
    let language = syntax::detect(path, text);
    if language >= 0 {
        let lang = syntax::language(language);
        opts.tab_width = max(1, lang.tab_width);
        let indent = editor::language_indent(lang.unit);
        opts.indent_width = if indent == 0 { opts.tab_width } else { indent };
        if lang.text_width >= 0 { opts.text_width = lang.text_width; }
    }
    editor::language_options(opts, language, data);
    if opts.indent_guides {
        let sample = hx::floor_char(text, min(text.len, pick::PREVIEW_PREFIX));
        let indent = hx::auto_detect_indent_style(text[..sample]);
        if indent >= 0 { opts.indent_width = if indent == 0 { opts.tab_width } else { indent }; }
    }
}

// Open documents are borrowed in full. Reuse an existing native syntax
// tree on large buffers, but never start a full parse or walk millions of
// off-screen bytes merely because an inactive buffer was highlighted.
fn large_open_preview(f: Frame&, path: const u8[:], text: const u8[:],
                      rows: const VisualLine[:], opts: const Options&) {
    if !opts.syntax || rows.len == 0 { return; }
    let first = rows[0].start;
    let past = min(text.len, rows[rows.len-1].end);
    if first >= past { return; }
    ensure_syntax_generation(f);
    if past-first <= 131072 && opts.language >= 0 {
        if cached_highlights(f.native_cache, opts.revision, opts.language, first, past,
                             opts.rainbow_brackets, f.syntax_spans) { return; }
        for &parser in ts::parsers {
            if parser.handle > 0 && parser.role == ts::DOCUMENT && parser.language == opts.language &&
               parser.revision == opts.revision && parser.asked.since == 0 {
                ts::be_patient(opts.revision, POPUP_NS);
                let ok = native_highlights(f, opts.language, text, first, past, opts, true);
                ts::impatient();
                if ok { return; }
                break;
            }
        }
    }
    highlight_preview(f, path, text, rows, opts);
}

fn render_preview(f: Frame&, a: Rect, path: const u8[:], text: const u8[:],
                  line: i64, options: const Options&, last_line: i64 = -1) {
    let inner = bordered(f, a, "", f.background, f.background);
    let content = clip_left(clip_right(inner, 1), 1);
    if line == pick::PREVIEW_PLACEHOLDER || line == pick::PREVIEW_LOADING { preview_message(f, content, text); return; }
    if area(content) == 0 { return; }
    if line == pick::PREVIEW_DIRECTORY { directory_preview(f, content, text); return; }
    if path.len == 0 && text.len == 0 { return; }
    var opts = options;
    opts.cursor_smear = false;
    opts.follow_cursor = false;
    opts.ruler = 0;
    let open = options.revision >= 0;
    var prepared = -1;
    if !open {
        disk_preview_options(opts, path, text, f.layout_bytes);
        let partial = line < 0 && text.len >= pick::PREVIEW_PREFIX-4;
        prepared = pick::prepared_preview(path, text);
        if !partial && prepared < 0 { opts.revision = preview_revision(f, text); }
    }
    let target = max(0, line);
    let stop = max(line, last_line);
    let span = max(0, stop-target);
    let center_line = if span < content.height { target + span/2 } else { target };
    var row = if span < content.height { max(0, center_line-content.height/2) } else { target };
    var start_index = 0;
    // The active document already has a line index. For a different
    // open document retain the previous jump's nearby line checkpoint.
    let indexed = open && hx::lines_indexed(text.len, opts.revision);
    if f.preview_lines.revision != opts.revision || f.preview_lines.size != text.len {
        f.preview_lines = LineCache { revision: opts.revision, size: text.len, .. };
    }
    var pos = cached_line_at(text, f.preview_lines, row, opts.revision);
    let no_hints: Inlay[0] = [];
    var rows: VisualLine[>..] = [];
    var center = 0;
    let budget = if wraps(content.width, opts) { content.width*content.height*4 } else { content.width*8 };
    let limit = clamp(budget, 1024, 65536);
    // A final newline leaves an editable empty line. Buffer and jump
    // pickers can target it just like any other logical source row.
    if (pos == text.len && row > 0 && row >= hx::line_count(text, opts.revision)) ||
       (last_line >= 0 && last_line < line) {
        f.preview_lines = LineCache {};
        preview_message(f, content, "<Invalid file location>");
        return;
    }
    loop {
        // Use the word-at-a-time newline scan for large minified rows.
        let next = if indexed { hx::line_pos(text, row+1, opts.revision) }
                   else { pos + hx::line_pos(text[pos..], 1) };
        let end = pos + hx::end_without_line_ending(text[pos..next]);
        if row == target { start_index = rows.len; }
        if row == center_line { center = rows.len; }
        let clipped = if end-pos > limit { hx::floor_grapheme(text, pos+limit) } else { end };
        format_line(rows, text, row, pos, clipped, content.width, opts, no_hints);
        if end == text.len || (row >= center_line && rows.len >= center+content.height) { break; }
        pos = next;
        row += 1;
    }
    if stop > row && stop > hx::line_count(text, opts.revision) {
        preview_message(f, content, "<Invalid file location>");
        return;
    }
    // Rope allows the gap just beyond the final line as a range bound.
    if center_line > row { center = rows.len-1; }
    if target > row { start_index = rows.len-1; }
    let first = min(start_index, max(0, center-content.height/2));
    let last = min(rows.len, first+content.height);
    var cache = LineCache {};
    f.syntax_spans.clear();
    let past = min(text.len, rows[last-1].end);
    if open && text.len > 1048576 {
        large_open_preview(f, path, text, rows[first..last], opts);
    } else if opts.revision < 0 && (prepared < 0 || !preview_styles(f, prepared, rows[first].start, past, opts)) {
        highlight_preview(f, path, text, rows[first..last], opts);
    } else if opts.revision >= 0 {
        ts::be_patient(opts.revision, POPUP_NS);
        highlight_document(f, path, text, rows[first].line_start, past, cache, opts);
        ts::impatient();
    }
    if f.diagnostics.len > 0 {
        if f.diagnostics.len > 1 { sort(f.diagnostics) { a, b => a.start < b.start }; }
        diagnostic_overlays(f.theme, f.diagnostics, f.syntax_spans, rows[first].start, past);
        sort(f.syntax_spans) { a, b => a.start < b.start };
    }
    let highlight = get_style(f.theme, if scope_index(f.theme, "ui.highlight") >= 0 { "ui.highlight" } else { "ui.selection" });
    for visual, i in rows[first..last] {
        if line >= 0 && visual.line >= line && visual.line <= stop {
            set_style(f, rect(content.x, content.y+i, content.width, 1), highlight);
        }
    }
    let ctx = ViewContext { body: content, gutter: 0, left: 0, cursor: -1,
                            current_row: target, current_col: 0, matching: -1,
                            focused: false, primary: 0, insert: false,
                            paint: document_paint(f, opts, editor::Mode.Normal), preview: true };
    var empty: hx::Range[>..] = [];
    draw_document(f, text, empty, rows[first..last], ctx, opts);
    f.syntax_spans.clear();
}

fn picker(f: Frame&, table: pick::Table, query: const u8[:], items: const u8[:],
          selected: i64, total: i64 = -1, cursor: i64 = -1, preview: const u8[:] = "",
          preview_path: const u8[:] = "", preview_line: i64 = -1, options: Options = Options {},
          matched: i64 = -1, running: bool = false,
          path_query: const u8[:] = "", preview_last_line: i64 = -1, preview_enabled: bool = false,
          suggestion: const u8[:] = "", selected_byte: i64 = -1) {
    // DAP switch pickers are direct compositor children in commands/dap.rs.
    // They alone extend through the editor status and message rows.
    let a = if table == pick::Table.Threads || table == pick::Table.Frames { f.bounds } else { overlaid(f.bounds) };
    if a.width > 72 && (preview_enabled || preview.len > 0 || preview_path.len > 0) {
        let left = rect(a.x, a.y, a.width/2, a.height);
        render_picker(f, left, table, query, items, selected, total, cursor, matched, running, path_query,
                      suggestion, options.cursor_insert, selected_byte);
        render_preview(f, clip_left(a, left.width), preview_path, preview, preview_line, options, preview_last_line);
    } else {
        render_picker(f, a, table, query, items, selected, total, cursor, matched, running, path_query,
                      suggestion, options.cursor_insert, selected_byte);
    }
}

let CHANGE_SCOPES: Named<const u8[:]>[6] = [
    Named { "modified", "diff.delta" }, Named { "added", "diff.plus" }, Named { "untracked", "diff.plus" },
    Named { "conflict", "diff.delta.conflict" }, Named { "deleted", "diff.minus" },
    Named { "renamed", "diff.delta.moved" },
];
let SEVERITY_SCOPES: Named<const u8[:]>[4] = [
    Named { "ERROR", "error" }, Named { "WARN", "warning" }, Named { "INFO", "info" }, Named { "HINT", "hint" },
];

fn change_column_style(f: const Frame&, value: const u8[:]) -> Style {
    let scope, _ = CHANGE_SCOPES.named(value);
    themed(f, scope)
}

fn diagnostic_column_style(f: const Frame&, value: const u8[:]) -> Style {
    let scope, known = SEVERITY_SCOPES.named(value);
    if known { themed(f, scope) } else { f.base }
}

// A picker that returns from below another one keeps its measured widths.
struct TableWidths { picker: i64, columns: i64[pick::MAX_COLUMNS] }
var covered_tables: TableWidths[>..] = [];

fn switch_table(f: Frame&, table: pick::Table, picker: i64, covering: bool) {
    if picker > f.picker_opened && !covering { covered_tables.clear(); }
    else if picker > f.picker_opened && f.picker_columns.len > 0 {
        var columns: i64[pick::MAX_COLUMNS] = [0;pick::MAX_COLUMNS];
        for w, i in f.picker_columns { columns[i] = w; }
        covered_tables.push(TableWidths { f.picker_opened, columns });
    }
    f.picker_opened = picker;
    f.picker_columns.clear();
    for widths in covered_tables {
        if widths.picker != picker { continue; }
        f.picker_table = table;
        for _, i in pick::columns(table) { f.picker_columns.push(widths.columns[i]); }
    }
}

// Picker columns from commands.rs, commands/lsp.rs and commands/syntax.rs.
// Headings participate in measurement even when the query matches zero rows.
fn column_page(f: Frame&, body: Rect, table: pick::Table, items: const u8[:],
               rows: const TextLine[:], selected: i64, query: const u8[:], cursor: i64) {
    var columns = pick::Columns {};
    pick::parse_columns(table, query, columns, cursor);
    let fields = pick::columns(table);
    let header = rect(body.x, body.y-1, body.width, 1);
    let heading = themed(f, "ui.picker.header");
    if fields.len > 1 { fill(f, header, heading); }
    let overlay = get_style(f.theme, "ui.text.focus");
    let focus = patch(f.base, overlay);
    let service = pick::service_columns(table);
    let truncate = fields[0] != pick::KIND && fields[0] != pick::SEVERITY;
    var widths: i64[pick::MAX_COLUMNS] = [0;pick::MAX_COLUMNS];
    var offsets: i64[>..] = [];
    var slots: i64[>..] = [];
    // Rust keeps its measured widths across query edits and pages. This
    // also keeps the headers aligned when a filter has no remaining hits.
    if f.picker_table != table || f.picker_columns.len == 0 {
        f.picker_table = table;
        f.picker_columns.clear();
        for field in fields { f.picker_columns.push(pick::COLUMN_NAMES[field].len); }
    }
    for row, i in rows {
        let active = f.list_offset+i == selected;
        let line = rect(body.x, body.y+i, body.width, 1);
        fill(f, line, if active { focus } else { f.base });
        if active { let _ = set_string(f, line.x, line.y, " > ", line.width, focus); }
        var p = row.start;
        offsets.push(p);
        for _, j in fields {
            let end = pick::column_end(items[..row.end], p, j == fields.len-1);
            let slot, measured = measure_item(f.picker_rows, f.list_offset+i, j, items[p..end]);
            slots.push(slot);
            f.picker_columns[j] = max(f.picker_columns[j], measured);
            p = min(row.end, end+1);
        }
    }
    for w, i in f.picker_columns { widths[i] = w; }
    var x = body.x+3;
    var matcher = fuzzy::Matcher {};
    var positions: i64[>..] = [];
    // The layout solver satisfies fixed lengths from left to right. The
    // last column takes the remaining cells, which can be none at all.
    for field, j in fields {
        let room = right(body)-x;
        let width = if j == fields.len-1 { room } else { min(widths[j], room) };
        if width <= 0 { break; }
        let name = pick::COLUMN_NAMES[field];
        let scope = if columns.active == field { "ui.picker.header.column.active" }
                    else { "ui.picker.header.column" };
        if fields.len > 1 {
            let top = rect(x, header.y, width, 1);
            table_row(f, top, name, widths[j..j+1], patch(heading, get_style(f.theme, scope)),
                      RowLook { truncate_start: truncate, .. });
        }
        fuzzy::parse(matcher, pick::local_pattern(columns, table, field), pick::column_paths(table));
        for row, i in rows {
            let start = offsets[i];
            let end = pick::column_end(items[..row.end], start, j == fields.len-1);
            offsets[i] = min(row.end, end+1);
            let value = items[start..end];
            let active = f.list_offset+i == selected;
            let slot = slots[i*fields.len+j];
            row_matches(f.picker_rows, slot, matcher, value, positions);
            let measured = if slot < 0 { -1 } else { f.picker_rows.entries[slot].width };
            let cell = rect(x, body.y+i, width, 1);
            let style = if field == pick::SEVERITY { diagnostic_column_style(f, value) }
                        else if field == pick::STAGED || field == pick::UNSTAGED { change_column_style(f, value) }
                        else if active { focus } else { f.base };
            let path = if service || field != pick::PATH { PathStyle.Plain }
                       else if table == pick::Table.Jumps { PathStyle.Location } else { PathStyle.Path };
            table_row(f, cell, value, widths[j..j+1], style,
                      RowLook { positions, truncate, path, if active { overlay } else { Style {} }, measured });
        }
        x += width+1;
    }
}
