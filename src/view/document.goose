// helix-view/src/document.rs. Inactive text and per-view selections are
// held in reusable spans. The active buffer uses a resizable array so
// ordinary edits need no allocation or copy of the unchanged prefix.
namespace editor;
import os;
import slice_pool;
import core.history;
import core.auto_pairs;
import core.indent;
import core.selection;
import core.syntax;
import core.syntax.config;
import core.line_ending;
import core.chars;
import stdx.path;
import view.graphics;

enum Mode { Normal, Select, Insert }
fn mode_name(mode: Mode) -> const u8[:] {
    match mode {
        Normal => "normal",
        Select => "select",
        Insert => "insert",
    }
}

var text_pool = slice_pool<u8> {};
var range_pool = slice_pool<hx::Range> {};

struct Document {
    path: u8[..4096] = "",
    encoding: u8[..64] = "utf-8",
    bom: bool = false,
    active: bool = true,
    readonly: bool = false,
    crlf: bool = false,
    tab_width: i64 = 4,
    indent: i64 = 0, // DEFAULT_INDENT in Helix is a tab until detection or configuration.
    language: i64 = -1,
    manual_language: u8[..128] = "",
    last_disk: path::Metadata = path::Metadata {},
    branch: hx::Branch = hx::Branch {},
    revision: i64 = 0,
    last_access: i64 = 0,
    last_edit: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    trim_trailing: i64 = -1,
    insert_final_newline: i64 = -1,
    text_width: i64 = 0,
}

struct ViewState {
    view: i64,
    doc: i64,
    vp: tui::Viewport = tui::Viewport {},
    primary: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
}

fn set_language(doc: Document&, id: i64) {
    doc.language = id;
    doc.manual_language.clear();
    doc.text_width = 0;
    doc.tab_width = 4;
    doc.indent = 0;
    if id >= 0 {
        let lang = syntax::language(id);
        doc.text_width = lang.text_width;
        doc.tab_width = lang.tab_width;
        doc.indent = if lang.unit == "\t" { 0 } else { clamp(lang.unit.len,1,16) };
    }
}

fn detect(doc: Document&, text: const u8[:]) {
    set_language(doc,syntax::detect(doc.path,text));
    let indent = hx::auto_detect_indent_style(text);
    if indent >= 0 { doc.indent = indent; }
    doc.crlf = hx::auto_detect_line_ending(text) == "\r\n";
}

fn eol(doc: const Document&) -> const u8[:] { if doc.crlf { "\r\n" } else { "\n" } }

fn comment_token(doc: const Document&) -> const u8[:] {
    if doc.language < 0 { return ""; }
    return syntax::language(doc.language).comment;
}

fn comment_tokens(doc: const Document&) -> const u8[:] {
    if doc.language < 0 { return ""; }
    return syntax::language(doc.language).comment_tokens;
}

fn load_pairs(pairs: const u8[:], out: hx::Pair[>..]&) {
    if pairs == "default" { out.append(hx::DEFAULT_PAIRS); return; }
    var i = 0;
    while i < pairs.len {
        let a = hx::char_at(pairs,i);
        i = hx::next_char(pairs,i);
        if i >= pairs.len { break; }
        let b = hx::char_at(pairs,i);
        i = hx::next_char(pairs,i);
        out.push(hx::Pair { open:a, close:b });
    }
}

fn stored_ranges(s: ViewState) -> hx::Range[:] {
    return range_pool.items[s.start..s.end];
}

fn store_selection(state: ViewState&, ranges: const hx::Range[:], primary: i64) {
    if state.end-state.start != ranges.len {
        if state.end != state.start { free_slice(range_pool,stored_ranges(state)); }
        let span = alloc_copy(range_pool,ranges);
        state.start = range_pool.items.range_index(span);
        state.end = state.start + span.len;
    } else { stored_ranges(state).move_from(ranges); }
    state.primary = primary;
}

fn release_state(state: ViewState&) {
    if state.start != state.end { free_slice(range_pool,stored_ranges(state)); }
    state.end = state.start;
    state.view = -1;
}

fn stored_text(doc: const Document&) -> const u8[:] {
    return text_pool.items[doc.start..doc.end];
}

fn release_text(doc: Document&) {
    if doc.start != doc.end { free_slice(text_pool,text_pool.items[doc.start..doc.end]); }
    doc.end = doc.start;
}

fn store_text(doc: Document&, text: const u8[:]) {
    release_text(doc);
    if text.len == 0 { return; }
    let span = alloc_copy(text_pool,text);
    doc.start = text_pool.items.range_index(span);
    doc.end = doc.start+span.len;
}
