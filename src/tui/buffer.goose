// Port of helix-tui/src/buffer.rs. A width of zero means the cell is covered
// by the preceding wide grapheme.
namespace tui;
import std;
import core.chars;
import core.selection;
import view.graphics;
import tui.backend.protocol;
import term.ui.cursor_graphics;
import view.theme;
import term.ui.picker.table;

struct TextLine { start: i64, end: i64, width: i64 = 0 }

// 32 bytes, so that rows compare fast. A glyph of several characters is at
// its place in the arena and has a size. Others are the character itself.
struct Cell {
    style: Style = Style {},
    glyph: i32 = 32,
    source: i32 = -1,
    size: i16 = 0,
    width: i16 = 1,
}

struct Cursor {
    x: i64 = -1,
    y: i64 = -1,
    kind: CursorShape = CursorShape.Hidden,
}

struct Diagnostic {
    line: i64,
    start: i64,
    end: i64,
    severity: i64,
    message_start: i64 = 0,
    message_end: i64 = 0,
    unnecessary: bool = false,
    deprecated: bool = false,
    level_present: bool = true,
    code_start: i64 = 0,
    code_end: i64 = 0,
    in_gutter: bool = true,
}

struct Hunk { first: i64, past: i64, added: bool, removed: bool }
struct Breakpoint {
    line: i64, verified: bool, active: bool,
    condition: bool, log: bool, frame_only: bool,
}
struct Highlight { start: i64, end: i64, style: Style, order: i64 = 0 }
// In place of the left edge: these colors are not final and only serve until
// the parser is done.
const EARLY_COLORS = -2;
// Only a nonnegative, globally unique document revision may be reused.
struct HighlightSlot {
    revision: i64 = -1,
    language: i64 = -1,
    first: i64 = 0,
    past: i64 = 0,
    rainbow: bool = false,
    left: i64 = -1,
    width: i64 = -1,
    start: i64 = 0,
    end: i64 = 0,
    used: i64 = 0,
}

// Keep independent ranges for split panes. A single shared entry would
// force two different documents through the parser on every cursor move.
struct HighlightCache {
    entries: HighlightSlot[4] = [HighlightSlot {};4],
    clock: i64 = 0,
    spans: Highlight[>..] = [],
}

fn clear_cache(cache: HighlightCache&) {
    for &entry in cache.entries { entry = HighlightSlot {}; }
    cache.spans.clear();
    cache.clock = 0;
}

fn cached_highlights(cache: HighlightCache&, revision: i64, language: i64,
                     first: i64, past: i64, rainbow: bool, out: Highlight[>..]&,
                     left: i64 = -1, width: i64 = -1) -> bool {
    if revision < 0 { return false; }
    for &entry in cache.entries {
        if entry.revision != revision || entry.language != language || entry.rainbow != rainbow ||
           entry.left != left || entry.width != width { continue; }
        let exact = entry.first == first && entry.past == past;
        // Whole lines may also be a part of what is cached.
        if !exact && (left != -1 || entry.first > first || entry.past < past) { continue; }
        cache.clock += 1;
        entry.used = cache.clock;
        if exact { out.append(cache.spans[entry.start..entry.end]); return true; }
        for &span in cache.spans[entry.start..entry.end] {
            if span.end > first && span.start < past { out.push(span); }
        }
        return true;
    }
    false
}

fn cache_highlights(cache: HighlightCache&, revision: i64, language: i64,
                    first: i64, past: i64, rainbow: bool, values: const Highlight[:],
                    left: i64 = -1, width: i64 = -1) {
    if revision < 0 || (left < 0 && past-first > 4194304) || values.len > 58254 { return; }
    var slot = 0;
    for &entry, i in cache.entries {
        if entry.used < cache.entries[slot].used { slot = i; }
    }
    let old = cache.entries[slot];
    let len = old.end-old.start;
    if len > 0 {
        cache.spans[old.start..cache.spans.len-len].move_from(cache.spans[old.end..]);
        cache.spans.pop_n(len);
        for &entry in cache.entries {
            if entry.start >= old.end { entry.start -= len; entry.end -= len; }
        }
    }
    cache.clock += 1;
    let current = HighlightSlot { language: language, revision: revision, first: first, past: past, rainbow: rainbow,
                                  left: left, width: width, start: cache.spans.len, end: cache.spans.len+values.len,
                                  used: cache.clock, .. };
    cache.entries[slot] = current;
    cache.spans.append(values);
}

struct LexicalCheckpoint { byte: i64, state: LexicalState }

struct ColorSample { start: i64, end: i64, r: f64, g: f64, b: f64, a: f64, order: i64 }

// A jump label follows all other inlays at the same byte, replacing one
// source grapheme instead of moving it to the right.
enum InlayKind { Other, Type, Parameter, Padding, JumpLabel }

struct Inlay {
    pos: i64, start: i64, end: i64, columns: i64 = 0, color: i64 = INHERIT,
    kind: InlayKind = InlayKind.Other,
    word: bool = false, tab: bool = false, newline: bool = false, whitespace: bool = false,
}

// Editor panes own their saved cells and UTF-8 bytes separately from both
// live back buffers. See term/ui/editor/render_cache.goose for replay.
struct RenderKey {
    bounds: Rect,
    top: i64,
    left: i64,
    part: i64,
    virtual_offset: i64,
    gutter: i64,
    primary: i64,
    size: i64,
    generation: i64,
    focused: bool,
    terminal_focused: bool,
    expanded: bool,
    options: Options,
}

struct RenderEntry {
    key: RenderKey,
    used: i64,
    cells: i64,
    start: i64,
    split: i64,
    end: i64,
    origin: i64,
    cursor: Cursor,
    target: CursorTarget,
    wake: bool,
    overlapped: bool,
}

// Fixed per-item payload bounds keep 512 metadata records plus the
// pattern under 2 MiB. Longer labels and patterns render uncached.
const MAX_ROW_ENTRIES = 512;
const ROW_SOURCE_BYTES = 3072;
struct RowCell {
    item: i64,
    column: i64,
    used: i64,
    width: i64,
    generation: i64 = -1,
    source: u8[..ROW_SOURCE_BYTES] = "",
    indices: i64[..96] = [],
}

struct RowCache {
    enabled: bool = false,
    table: pick::Table = pick::Table.Files,
    pattern: u8[..4096] = "",
    paths: bool = false,
    generation: i64 = 0,
    clock: i64 = 0,
    hits: i64 = 0,
    columns: i64 = 1,
    lookup: i64[MAX_ROW_ENTRIES] = [0;MAX_ROW_ENTRIES],
    entries: RowCell[>..] = [],
}

enum PopupKind { Hover, Signature, Shell, Variables, InvalidRegex }

// Signature help and completion documentation can be visible together.
// The label and its Markdown document share storage but keep independent
// row and highlight offsets, as each section is drawn in its own viewport.
struct SignatureKey {
    maximum: i64 = 0, index_width: i64 = 0,
    active_start: i64 = -1, active_end: i64 = -1,
    language_len: i64 = 0, label_len: i64 = -1,
}
struct PreparedSignature {
    key: SignatureKey = SignatureKey {},
    width: i64 = 0, source_len: i64 = 0, label_end: i64 = 0,
    label_spans: i64 = 0, label_rows: i64 = 0,
    bytes: u8[>..] = [],
}

struct PreviewEdit {
    start: i64, end: i64, from: i64, past: i64,
    row: i64, last: i64, shifted: i64, final_row: i64,
}

struct ColumnEntry { head: i64, col: i64 }
struct ColumnCache {
    revision: i64 = -1,
    size: i64 = 0,
    tab_width: i64 = 0,
    left: i64 = 0,
    width: i64 = 0,
    entries: ColumnEntry[>..] = [],
}

root struct Frame {
    layout_revision: i64 = 0,
    layout_bytes: u8[>..] = [],
    bounds: Rect = Rect {},
    cursor: Cursor = Cursor {},
    presented: Cursor = Cursor {},
    completion_anchor: Cursor = Cursor {},
    completion_visible: bool = false,
    // The last frame had both a popup and a completion menu.
    popup_beside_menu: bool = false,
    completion_area: Rect = Rect {},
    completion_index: i64 = -1,
    provisional: bool = false,
    provisional_mouse: bool = false,
    provisional_view: Viewport = Viewport {},
    provisional_revision: i64 = -1,
    provisional_snapshot: i64 = -1,
    provisional_primary: i64 = 0,
    provisional_ranges: hx::Range[>..] = [],
    provisional_edits: PreviewEdit[>..] = [],
    provisional_text: u8[>..] = [],
    terminal_focused: bool = true,
    cursor_target: CursorTarget = CursorTarget {},
    graphics: CursorGraphics = CursorGraphics {},
    force_clear: bool = true,
    list_area: Rect = Rect {},
    list_offset: i64 = 0,
    list_count: i64 = 0,
    menu_scroll: i64 = 0,
    menu_visible: bool = false,
    menu_source: u8[>..] = [],
    menu_revision: i64 = -1,
    menu_first: i64 = 0, menu_total: i64 = 0,
    menu_items: TextLine[>..] = [],
    menu_columns: i64[>..] = [],
    picker_table: pick::Table = pick::Table.Files, picker_columns: i64[>..] = [], picker_opened: i64 = 0,
    picker_visible: bool = false,
    picker_rows: RowCache = RowCache {},
    theme: Theme = Theme {},
    requested: u8[..256] = "",
    // The theme that a canceled preview returns to.
    settled: Theme = Theme {},
    previewing: bool = false,
    protocol_epoch: i64 = -1,
    background: Style = Style {},
    base: Style = Style {},
    syntax_spans: Highlight[>..] = [],
    syntax_generation: i64 = -1,
    native_cache: HighlightCache = HighlightCache {},
    // The pane that is drawn without the colors of its parser, since when,
    // or zero, and whether it has those of the lexer instead.
    plain_view: i64 = -1,
    plain_since: i64 = 0,
    plain_lexed: bool = false,
    columns: ColumnCache = ColumnCache {},
    render_clock: i64 = 0,
    render_hits: i64 = 0,
    render_entries: RenderEntry[>..] = [],
    render_cells: Cell[>..] = [],
    render_bytes: u8[>..] = [],
    lexical_language: i64 = AUTO_LANGUAGE,
    lexical_revision: i64 = -1,
    lexical_size: i64 = -1,
    lexical_stride: i64 = 4096,
    lexical_points: LexicalCheckpoint[>..] = [],
    preview_revision: i64 = -1,
    preview_lines: LineCache = LineCache {},
    preview_source: u8[>..] = [],
    // Cache one visible documentation page between frames. Narrowing or
    // widening the terminal only invalidates its wrapped row boundaries.
    popup_source: u8[>..] = [],
    popup_text: u8[>..] = [],
    popup_spans: Highlight[>..] = [],
    popup_rows: TextLine[>..] = [],
    popup_swatches: bool = false,
    popup_values: bool = false,
    popup_width: i64 = -1,
    popup_measure: i64 = 0,
    popup_measured_rows: i64 = 0,
    signature: PreparedSignature = PreparedSignature {},
    signature_spans: Highlight[>..] = [],
    signature_rows: TextLine[>..] = [],
    popup_pages: i64 = -1,
    popup_scrollable: bool = false,
    popup_area: Rect = Rect {},
    popup_anchor: Cursor = Cursor {},
    popup_kind: PopupKind = PopupKind.Hover,
    popup_attached: bool = false,
    cells: Cell[>..] = [],
    // Some glyph covers a cell that something else was drawn into.
    overlapped: bool = false,
    glyphs: u8[>..] = [],
    previous: Cell[>..] = [],
    prev_glyphs: u8[>..] = [],
    // Per-document decorations consumed by the next draw_view.
    diagnostics: Diagnostic[>..] = [],
    document_diagnostics: i64[4] = [-1;4],
    diagnostic_due: i64 = -1,
    diagnostic_wake: bool = false,
    diagnostic_tick: i64 = -1,
    // When the first of the lines that the cursors moved to settles.
    diagnostic_settle: i64 = -1,
    hunks: Hunk[>..] = [],
    breakpoints: Breakpoint[>..] = [],
    highlights: Highlight[>..] = [],
    inlays: Inlay[>..] = [],
    labels: u8[>..] = [],
    colors: ColorSample[>..] = [],
    color_swatches: bool = true,
    color_values: bool = false,
}

// Providers can pass document totals while sending only visible messages.
// Without totals the statusline counts the diagnostics in this frame.
fn diagnostic_counts(f: Frame&, counts: i64[4]) {
    f.document_diagnostics = counts;
}

fn diagnostic(f: Frame&, line: i64, start: i64, end: i64, severity: i64,
              message: const u8[:] = "", unnecessary: bool = false, deprecated: bool = false,
              level_present: bool = true, code: const u8[:] = "", in_gutter: bool = true) {
    let at = f.labels.len;
    f.labels.append(message);
    let split = f.labels.len;
    f.labels.append(code);
    f.diagnostics.push(Diagnostic {
        line: line, start: start, end: max(end, start), severity: clamp(severity, 1, 4),
        message_start: at, message_end: split,
        unnecessary: unnecessary, deprecated: deprecated, level_present: level_present,
        code_start: split, code_end: f.labels.len, in_gutter: in_gutter
    });
}

fn hunk(f: Frame&, first: i64, past: i64, kind: const u8[:]) {
    f.hunks.push(Hunk {
        first: first, past: max(first + 1, past),
        added: kind == "add", removed: kind == "delete" || first == past
    });
}

fn breakpoint(f: Frame&, line: i64, verified: bool, active: bool, condition: bool = false,
              log: bool = false, frame_only: bool = false) {
    f.breakpoints.push(Breakpoint { line: line, verified: verified, active: active,
                                   condition: condition, log: log, frame_only: frame_only });
}

// EditorView applies document references and snippet tabstops after the
// link, color and diagnostic layers. Keep the low bits for insertion
// order within each layer, independent of the order of service replies.
const DOCUMENT_HIGHLIGHT_ORDER = 1 << 32;
const TABSTOP_ORDER = 2 << 32;

fn highlight_style(f: Frame&, start: i64, end: i64, style: Style, layer: i64 = 0) {
    if end > start {
        f.highlights.push(Highlight { start: start, end: end, style: style, order: layer+f.highlights.len });
    }
}

fn highlight(f: Frame&, start: i64, end: i64, scope: const u8[:]) {
    var index = scope_exact(f.theme, scope);
    var layer = 0;
    if scope == "markup.link.url" {
        if index < 0 { index = scope_exact(f.theme, "markup.link"); }
    } else if scope == "ui.highlight" {
        layer = DOCUMENT_HIGHLIGHT_ORDER;
        if index < 0 { index = scope_exact(f.theme, "ui.selection"); }
        if index < 0 { index = scope_exact(f.theme, "ui.cursor"); }
    } else if scope == "tabstop" { layer = TABSTOP_ORDER; }
    else if index < 0 { index = scope_index(f.theme, scope); }
    if index >= 0 { highlight_style(f, start, end, f.theme.entries[index].style, layer); }
}

fn document_color(f: Frame&, start: i64, end: i64, r: f64, g: f64, b: f64, a: f64) {
    if start < 0 || end <= start { return; }
    f.colors.push(ColorSample { start: start, end: end, r: r, g: g, b: b, a: a, order: f.colors.len });
}

fn inlay(f: Frame&, pos: i64, label: const u8[:], color: i64 = INHERIT, kind: InlayKind = InlayKind.Other) {
    if label.len == 0 { return; }
    let start = f.labels.len;
    f.labels.append(label);
    f.inlays.push(Inlay { pos: pos, start: start, end: f.labels.len, color: color, kind: kind, .. });
}

fn clear_decorations(f: Frame&) {
    f.syntax_spans.clear();
    f.diagnostics.clear();
    f.document_diagnostics = [-1;4];
    f.hunks.clear();
    f.breakpoints.clear();
    f.highlights.clear();
    f.inlays.clear();
    f.labels.clear();
    f.colors.clear();
}

fn themed(f: const Frame&, scope: const u8[:]) -> Style {
    patch(f.base, get_style(f.theme, scope))
}

// Buffer::clear_with resets every cell before applying the supplied
// scope. Absent colors in these layers therefore use terminal defaults.
fn cleared(f: const Frame&, scope: const u8[:]) -> Style {
    patch(base_style(), get_style(f.theme, scope))
}

fn frame_layout(f: Frame&, layout: const Layout&, data: const u8[:]) {
    if f.layout_revision == layout.revision { return; }
    f.layout_bytes.clear();
    f.layout_bytes.append(data);
    f.layout_revision = layout.revision;
}

// Editor::set_theme_preview keeps the first theme it replaces in memory.
fn end_preview(f: Frame&) {
    if !f.previewing { return; }
    copy_theme(f.theme, f.settled);
    f.previewing = false;
    protocol.uncolored = false;
}

// Application::load_configured_theme and Editor::set_theme. A theme without
// `ui.selection` leaves the theme in use alone. The syntax loader that came
// with the configuration then has no scopes and highlights nothing.
fn configure_theme(f: Frame&, name: const u8[:], preview: bool) {
    if !preview && f.previewing && !protocol.reread { end_preview(f); return; }
    if f.theme.name == name && name.len != 0 && !protocol.reread && !protocol.uncolored &&
       (true_color() || is_16_color(f.theme)) { return; }
    var fresh = Theme {};
    var err: u8[>..] = [];
    if !read_named_theme(fresh, name, err) || (!true_color() && !is_16_color(fresh)) {
        let _ = read_named_theme(fresh, if true_color() { "default" } else { "base16_default" }, err);
    }
    if selectable(fresh) {
        if preview && !f.previewing { copy_theme(f.settled, f.theme); }
        f.previewing = preview;
        copy_theme(f.theme, fresh);
        protocol.uncolored = false;
    } else {
        end_preview(f);
        let first = f.theme.entries.len == 0;
        if first { let _ = load_theme(f.theme, "default"); }
        protocol.uncolored = protocol.uncolored || first || protocol.reread;
    }
    protocol.reread = false;
}

fn begin_frame(f: Frame&, cols: i64, rows: i64, theme_name: const u8[:], preview: bool = false) {
    f.diagnostic_tick = -1;
    f.diagnostic_settle = -1;
    f.popup_pages = -1;
    f.popup_scrollable = false;
    f.popup_area = Rect {};
    f.popup_beside_menu = f.popup_attached && f.completion_visible;
    if !f.popup_attached { f.popup_anchor = Cursor {}; }
    f.popup_attached = false;
    // Limit memory even if a terminal reports a bogus 65535x65535 geometry.
    let width = clamp(cols, 0, 65535);
    let bounds = rect(0, 0, width, min(rows, 1048576 / max(1, width)));
    if bounds != f.bounds { f.force_clear = true; f.bounds = bounds; }
    let name = requested_theme(theme_name, preview);
    if f.theme.name.len == 0 || protocol.reread || f.requested != name || f.protocol_epoch != protocol.epoch {
        f.requested.clear();
        if name.len <= f.requested.cap { f.requested.append(name); }
        f.force_clear = true;
        f.protocol_epoch = protocol.epoch;
        clear_cache(f.native_cache);
        f.render_entries.clear();
        f.render_cells.clear();
        f.render_bytes.clear();
        f.picker_rows.entries.clear();
        f.popup_source.clear();
        f.signature.bytes.clear();
        configure_theme(f, name, preview);
        protocol.theme.clear();
        protocol.theme.append(f.theme.name);
    }
    // EditorView sets the background on the whole surface. Apply ui.text
    // only where a widget actually paints text.
    f.background = cleared(f, "ui.background");
    f.base = patch(f.background, get_style(f.theme, "ui.text"));
    if !f.completion_visible { f.completion_anchor = Cursor {}; }
    if !f.provisional { f.provisional_mouse = false; }
    f.provisional = false;
    f.completion_visible = false;
    f.completion_area = Rect {};
    f.cursor = Cursor {};
    f.cursor_target = CursorTarget {};
    if !f.menu_visible { f.menu_scroll = 0; f.menu_source.clear(); f.menu_revision = -1; }
    f.menu_visible = false;
    if !f.picker_visible { f.picker_rows.entries.clear(); }
    f.picker_visible = false;
    f.list_area = Rect {};
    f.list_count = 0;
    f.cells.clear();
    f.cells.resize(area(bounds), Cell { style: f.background, .. });
    f.glyphs.clear();
    f.overlapped = false;
    clear_decorations(f);
}

fn cell_at(f: const Frame&, x: i64, y: i64) -> Cell {
    if !inside(f.bounds, x, y) { return Cell {}; }
    f.cells[y * f.bounds.width + x]
}

// A diagnostic-only row keeps its anchor for source queries, but ignores
// mouse selection. Encode the flag in the negative offsets below -1 so
// it travels with cached cells without growing every cell in the frame.
fn virtual_source(pos: i64) -> i32 { (-2-pos) as i32 }
fn source_offset(value: i64) -> i64 { if value < -1 { -2-value } else { value } }
fn virtual_row(f: const Frame&, x: i64, y: i64) -> bool { cell_at(f, x, y).source < -1 }
fn source_byte(f: const Frame&, x: i64, y: i64) -> i64 {
    source_offset(cell_at(f, x, y).source)
}

fn set_cursor(f: Frame&, x: i64, y: i64, kind: CursorShape) {
    if inside(f.bounds, x, y) {
        f.cursor = Cursor { x: x, y: y, kind: kind };
        f.cursor_target = CursorTarget {};
    }
}

// Buffer::set_string and clear_with write only their own cells. A wide
// glyph that starts left of them stays and still covers its second cell
// on the terminal. Leave such cells to cover_cells, once all is drawn.
fn note_overlap(f: Frame&, start: i64, end: i64) {
    if f.cells[start].width == 0 || (end < f.cells.len && f.cells[end].width == 0) { f.overlapped = true; }
}

// Buffer::diff_iter skips the cell after a wide glyph, whatever it holds.
// It also skips the cell after a hidden wide glyph. That one would show an
// older frame, so leave it blank.
fn cover_cells(f: Frame&) {
    if !f.overlapped { return; }
    f.overlapped = false;
    for y in f.bounds.height {
        let row = y*f.bounds.width;
        var leader = row;
        for i in row..row+f.bounds.width {
            let cell .= f.cells[i];
            let past = leader+f.cells[leader].width;
            if i == leader+1 && i < past {
                let hidden = cell.width;
                cell = Cell { style: cell.style, width: 0, source: cell.source, .. };
                if hidden > 1 && i+1 < row+f.bounds.width {
                    f.cells[i+1] = Cell { style: f.cells[i+1].style, .. };
                }
            } else if cell.width > 0 {
                // Other text can replace the padding of a cluster that
                // measures more than two cells.
                if i > leader && i < past { f.cells[leader].width = (i-leader) as i16; }
                leader = i;
            } else if i >= past {
                cell = Cell { style: cell.style, source: cell.source, .. };
                leader = i;
            }
        }
    }
}

// Buffer::clear_with_wide_edges. Only Popup removes both halves of a wide
// glyph that one of its sides cuts.
fn erase_edges(f: Frame&, r: Rect) {
    let a = intersection(f.bounds, r);
    if a.width == 0 { return; }
    for y in a.y..bottom(a) {
        let row = y*f.bounds.width;
        for edge in [row+a.x, row+right(a)] {
            if edge == row || edge == row+f.bounds.width { continue; }
            var i = edge-1;
            while i > row && f.cells[i].width <= edge-i && edge-i < SYMBOL_CAPACITY { i -= 1; }
            let width = f.cells[i].width;
            if width <= edge-i { continue; }
            for &cell in f.cells[i..min(i+width, row+f.bounds.width)] {
                cell = Cell { style: cell.style, source: cell.source, .. };
            }
        }
    }
}

// helix-tui/src/buffer.rs::Symbol stores at most 28 UTF-8 bytes per cell.
// The display fallback never changes a source range in the document.
const SYMBOL_CAPACITY = 28;

// Control bytes, including those in filenames or a language server message,
// cannot reach the terminal as control commands.
fn display_char(ch: i64) -> i32 {
    if ch < 32 { return (0x2400+ch) as i32; }
    if ch == 127 { return 0x2421; }
    if ch >= 128 && ch < 160 { return 0xfffd; }
    ch as i32
}

// glyph is one complete grapheme, never an escape sequence.
fn put(f: Frame&, x: i64, y: i64, glyph: const u8[:], width: i64, style: Style, source: i64 = -1) {
    if !inside(f.bounds, x, y) || width <= 0 || width > f.bounds.width - x { return; }
    let index = y * f.bounds.width + x;
    note_overlap(f, index, index+width);
    let source = source as i32;
    var cell = Cell { style: style, source: source, width: width as i16, .. };
    if glyph.len == 1 && glyph[0] >= 32 && glyph[0] < 127 { cell.glyph = glyph[0]; }
    else if glyph.len > SYMBOL_CAPACITY { cell.glyph = 0xfffd; cell.width = 1; }
    else if glyph.len > 0 {
        let ch, past = hx::decode_char(glyph, 0);
        cell.glyph = display_char(ch);
        if past < glyph.len && cell.glyph == ch && ch != 0xfffd {
            cell.glyph = f.glyphs.len as i32;
            cell.size = glyph.len as i16;
            f.glyphs.append(glyph);
        }
    }
    f.cells[index] = cell;
    // Buffer::set_string resets the cells behind a wide glyph. Their style
    // shows when a popup later covers only the left half.
    let covered: i16 = if cell.width == 1 { 1 } else { 0 };
    for i in index + 1..index + width { f.cells[i] = Cell { width: covered, source: source, .. }; }
}

fn fill(f: Frame&, r: Rect, style: Style) {
    let a = intersection(f.bounds, r);
    if a.width == 0 { return; }
    for y in a.y..bottom(a) {
        let start = y * f.bounds.width + a.x;
        let end = start + a.width;
        note_overlap(f, start, end);
        for i in start..end { f.cells[i] = Cell { style: style, .. }; }
    }
}

fn set_style(f: Frame&, r: Rect, style: Style) {
    let a = intersection(f.bounds, r);
    for y in a.y..bottom(a) {
        let start = y * f.bounds.width + a.x;
        for i in start..start + a.width { f.cells[i].style = patch(f.cells[i].style, style); }
    }
}

fn append_glyph(out: u8[>..]&, cell: Cell, data: const u8[:]) {
    if cell.width == 0 { return; }
    if cell.size > 0 { out.append(data[cell.glyph..cell.glyph+cell.size]); }
    else if cell.glyph < 128 { out.push(cell.glyph as u8); }
    else { push_utf8(out, cell.glyph); }
}

fn same_cell(f: const Frame&, index: i64) -> bool {
    let a .= f.cells[index];
    let b .= f.previous[index];
    if a.size != b.size || a.width != b.width || (a.size == 0 && a.glyph != b.glyph) || a.style != b.style {
        return false;
    }
    a.size == 0 || f.glyphs[a.glyph..a.glyph + a.size] == f.prev_glyphs[b.glyph..b.glyph + b.size]
}

fn snapshot(f: Frame&, area: Rect, out: u8[>..]&) {
    cover_cells(f);
    let a = intersection(f.bounds, area);
    for y in a.y..bottom(a) {
        if y != a.y { out.push('\n'); }
        let start = y * f.bounds.width + a.x;
        for i in start..start + a.width { append_glyph(out, f.cells[i], f.glyphs); }
    }
}
