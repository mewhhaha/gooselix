// helix-view/src/document.rs. Inactive text and per-view selections are
// held in reusable spans. The active buffer uses a resizable array so
// ordinary edits need no allocation or copy of the unchanged prefix.
namespace editor;
import os;
import slice_pool;
import core.history;
import core.editor_config;
import core.auto_pairs;
import core.indent;
import core.selection;
import core.syntax;
import core.syntax.config;
import core.syntax.transport;
import core.line_ending;
import core.chars;
import stdx.path;
import platform.linux;
import view.graphics;
import view.wrap_indicator;
import term.settings;

enum Mode { Normal, Select, Insert }
fn mode_name(mode: Mode) -> const u8[:] {
    match mode {
        Normal => "normal",
        Select => "select",
        Insert => "insert",
    }
}

fn mode_named(name: const u8[:]) -> Mode, bool {
    for mode in [Mode.Normal, Mode.Select, Mode.Insert] { if mode_name(mode) == name { return mode, true; } }
    return Mode.Normal, false;
}

var text_pool = slice_pool<u8> {};
var range_pool = slice_pool<hx::Range> {};

struct Document {
    workspace: i64 = -1,
    path: u8[..4096] = "",
    encoding: u8[..64] = "utf-8",
    bom: bool = false,
    active: bool = true,
    readonly: bool = false,
    crlf: bool = false,
    tab_width: i64 = 4,
    indent: i64 = 0, // DEFAULT_INDENT in Helix is a tab until detection or configuration.
    language: i64 = -1,
    last_disk: path::Metadata = path::Metadata {},
    branch: hx::Branch = hx::Branch {},
    revision: i64 = 0,
    // Counts the edits since the document was opened, for language servers.
    version: i64 = 0,
    // Keep room for any version still reachable through undo or redo.
    reserved_bytes: i64 = 0,
    last_access: i64 = 0,
    modified_since_accessed: bool = false,
    // An inactive document has its text in the pool or, if it is large, still
    // in the slot where it was active.
    slot: i64 = -1,
    start: i64 = 0,
    end: i64 = 0,
    editor_config: ec::Settings = ec::Settings {},
    text_width: i64 = -1, // None inherits the editor width. Zero is explicit.
}

struct ViewState {
    view: i64,
    doc: i64,
    vp: tui::Viewport = tui::Viewport {},
    primary: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
}

// Like helix-view/src/document.rs, all structural commands need a grammar.
fn has_syntax(doc: const Document&) -> bool { ts::available(doc.language) }

// helix-core/src/indent.rs::IndentStyle::from_str. The first
// character selects the style and the byte count determines its width.
fn language_indent(unit: const u8[:]) -> i64 {
    if starts_with(unit, " ") { clamp(unit.len, 1, 16) } else { 0 }
}

fn set_language(doc: Document&, id: i64) {
    doc.language = id;
    doc.text_width = -1;
    doc.tab_width = 4;
    if id >= 0 {
        let lang = syntax::language(id);
        doc.text_width = lang.text_width;
        doc.tab_width = lang.tab_width;
    }
    let settings = doc.editor_config;
    if settings.tab_width > 0 { doc.tab_width = settings.tab_width; }
    if settings.text_width > 0 { doc.text_width = settings.text_width; }
}

// Keep visual motion and rendering on exactly the same document format.
// Language settings override the global options one property at a time.
fn display_options(c: const Config&, doc: const Document&) -> tui::Options {
    var opts = c.view;
    opts.tab_width = doc.tab_width;
    opts.text_width = if doc.text_width >= 0 { doc.text_width } else { c.text_width };
    opts.indent_width = if doc.indent == 0 { doc.tab_width } else { doc.indent };
    opts.revision = doc.revision;
    language_options(opts, doc.language, c.layout_bytes);
    opts
}

// Editor panes and picker previews use the same per-language overrides.
fn language_options(opts: tui::Options&, id: i64, data: const u8[:]) {
    opts.language = id;
    if id >= 0 {
        let lang = syntax::language(id);
        if lang.rainbow_brackets >= 0 { opts.rainbow_brackets = lang.rainbow_brackets == 1; }
        if lang.soft_wrap >= 0 { opts.soft_wrap = lang.soft_wrap == 1; }
        if lang.wrap_at_text_width >= 0 { opts.wrap_at_text_width = lang.wrap_at_text_width == 1; }
        if lang.max_wrap >= 0 { opts.max_wrap = lang.max_wrap; }
        if lang.max_indent_retain >= 0 { opts.max_indent_retain = lang.max_indent_retain; }
        if lang.rulers.len > 0 {
            opts.ruler = 0;
            opts.ruler_language = id;
        }
        if lang.wrap_indicator != "\0" {
            tui::prepare_marker(opts, lang.wrap_indicator, id);
            return;
        }
    }
    tui::global_marker(opts, data);
}

fn detect_indent_and_line_ending(doc: Document&, text: const u8[:]) {
    let settings = doc.editor_config;
    let indent = if settings.indent >= 0 { settings.indent } else { hx::auto_detect_indent_style(text) };
    if indent >= 0 { doc.indent = indent; }
    else if doc.language >= 0 { doc.indent = language_indent(syntax::language(doc.language).unit); }
    else { doc.indent = 0; }
    if settings.line_ending >= 0 { doc.crlf = settings.line_ending == 1; }
    else if hx::next_lf(text, 0) < text.len { doc.crlf = hx::auto_detect_line_ending(text) == "\r\n"; }
}

fn detect(doc: Document&, text: const u8[:]) {
    set_language(doc, syntax::detect(doc.path, text));
    detect_indent_and_line_ending(doc, text);
}

fn eol(doc: const Document&) -> const u8[:] { if doc.crlf { "\r\n" } else { "\n" } }

fn comment_token(doc: const Document&) -> const u8[:] {
    if doc.language < 0 { return ""; }
    syntax::language(doc.language).comment
}

fn comment_tokens(doc: const Document&) -> const u8[:] {
    if doc.language < 0 { return ""; }
    syntax::language(doc.language).comment_tokens
}

fn load_pairs(pairs: const u8[:], out: hx::Pair[>..]&) {
    if pairs == "default" { out.append(hx::DEFAULT_PAIRS); return; }
    var i = 0;
    while i < pairs.len {
        let a = hx::char_at(pairs, i);
        i = hx::next_char(pairs, i);
        if i >= pairs.len { break; }
        let b = hx::char_at(pairs, i);
        i = hx::next_char(pairs, i);
        out.push(hx::Pair { open: a, close: b });
    }
}

fn stored_ranges(s: ViewState) -> hx::Range[:] {
    range_pool.items[s.start..s.end]
}

fn store_selection(state: ViewState&, ranges: const hx::Range[:], primary: i64) {
    if state.end-state.start != ranges.len {
        if state.end != state.start { free_slice(range_pool, stored_ranges(state)); }
        let span = alloc_copy(range_pool, ranges);
        state.start = range_pool.items.range_index(span);
        state.end = state.start + span.len;
    } else { stored_ranges(state).move_from(ranges); }
    state.primary = primary;
}

fn release_state(state: ViewState&) {
    if state.start != state.end { free_slice(range_pool, stored_ranges(state)); }
    state.end = state.start;
    state.view = -1;
}

fn pooled_text(doc: const Document&) -> const u8[:] { text_pool.items[doc.start..doc.end] }

fn stored_text(doc: const Document&) -> const u8[:] {
    if doc.slot >= 0 { hx::front_text(hx::slot(doc.slot)) } else { pooled_text(doc) }
}

fn release_text(doc: Document&) {
    if doc.start != doc.end { free_slice(text_pool, text_pool.items[doc.start..doc.end]); }
    doc.end = doc.start;
    if doc.slot >= 0 { hx::slot(doc.slot).parked = false; doc.slot = -1; }
}

// A fragmented pool can run out of contiguous space even when all live
// documents fit. Repack only when extending the backing region could
// overflow. All stored document references are offsets, updated here.
fn compact_text(docs: Document[:], id: i64, text: const u8[:]) {
    var packed: u8[>..] = [];
    for &d, i in docs {
        let start = packed.len;
        if i == id { packed.append(text); }
        else if d.end > d.start { packed.append(stored_text(d)); }
        d.start = start;
        d.end = packed.len;
    }
    recycle_all(text_pool);
    let used = min(text_pool.items.len, packed.len);
    if used > 0 { let _ = alloc_copy(text_pool, packed[..used]); }
    if used < packed.len { let _ = alloc_copy(text_pool, packed[used..]); }
}

fn store_text(docs: Document[:], id: i64, text: const u8[:]) {
    release_text(docs[id]);
    if text.len == 0 { return; }
    if text.len > unix::document_limit()-text_pool.items.len {
        compact_text(docs, id, text);
        return;
    }
    let span = alloc_copy(text_pool, text);
    docs[id].start = text_pool.items.range_index(span);
    docs[id].end = docs[id].start+span.len;
}
