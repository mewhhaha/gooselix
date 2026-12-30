// Port of helix-term/src/ui/text_decorations.rs and the selection overlays
// in editor.rs. Decorations are indexed by byte gaps in the original text.
// Virtual text never shifts a diagnostic or selection range.
namespace tui;
import std;
import core.selection;
import view.gutter;
import tui.buffer;
import tui.text;

struct Paint {
    selection: Style,
    primary_selection: Style,
    cursor: Style,
    primary_cursor: Style,
    cursor_kind: i64,
    match_bracket: Style,
    guide: Style,
    whitespace: Style,
    inlay: Style,
    type_hint: Style,
    parameter_hint: Style,
}

fn document_paint(f: const Frame&, opts: const Options&, mode: const u8[:]) -> Paint {
    let kind = if mode == "insert" { opts.cursor_insert }
        else if mode == "select" { opts.cursor_select } else { opts.cursor_normal };
    let selection = get_style(f.theme, "ui.selection");
    let primary_selection = get_style(f.theme, "ui.selection.primary");
    var cursor = get_style(f.theme, if mode == "insert" { "ui.cursor.insert" }
        else if mode == "select" { "ui.cursor.select" } else { "ui.cursor.normal" });
    var primary_cursor = get_style(f.theme, if mode == "insert" { "ui.cursor.primary.insert" }
        else if mode == "select" { "ui.cursor.primary.select" } else { "ui.cursor.primary.normal" });
    if cursor == (Style {}) { cursor = selection; }
    if primary_cursor == (Style {}) { primary_cursor = cursor; }
    if primary_cursor == (Style {}) { primary_cursor.add = REVERSED; }
    Paint {
        selection: selection, primary_selection: primary_selection,
        cursor: cursor, primary_cursor: primary_cursor, cursor_kind: kind,
        match_bracket: get_style(f.theme, "ui.cursor.match"),
        guide: get_style(f.theme, "ui.virtual.indent-guide"),
        whitespace: get_style(f.theme, "ui.virtual.whitespace"),
        inlay: get_style(f.theme, "ui.virtual.inlay-hint"),
        type_hint: get_style(f.theme, "ui.virtual.inlay-hint.type"),
        parameter_hint: get_style(f.theme, "ui.virtual.inlay-hint.parameter")
    }
}

fn line_has_cursor(text: const u8[:], ranges: const hx::Range[:], start: i64, end: i64) -> bool {
    var lo = 0;
    var hi = ranges.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if hx::cursor(text, ranges[mid]) < start { lo = mid + 1; }
        else { hi = mid; }
    }
    lo < ranges.len && hx::cursor(text, ranges[lo]) <= end
}

fn prepare_decorations(f: Frame&, wrapped: bool = false) {
    if f.inlays.len > 0 {
        // Label offsets preserve the order of the annotation layers at
        // each source byte, including padding before and after the hints.
        sort(f.inlays) { a, b => a.pos < b.pos || (a.pos == b.pos && a.start < b.start) };
        prepare_inlays(f,wrapped);
    }
    if f.diagnostics.len > 1 { sort(f.diagnostics) { a,b => a.start < b.start }; }
    // More severe diagnostics override lesser ones on overlapping ranges.
    for j in 4 {
        let severity = 4 - j;
        let style = get_style(f.theme, diagnostic_scope(severity));
        for d in f.diagnostics {
            if d.severity == severity { highlight_style(f, d.start, d.end, style); }
        }
    }
    if f.highlights.len > 1 {
        for &h, i in f.highlights { h.order = i; }
        sort(f.highlights) { a, b => a.start < b.start };
    }
}

// Keep ordinary unwrapped hints compact. In wrapped views a label can
// span several rows, so expose the same graphemes as DocumentFormatter.
// The payload remains in the frame's label arena.
fn prepare_inlays(f: Frame&, wrapped: bool) {
    var glyphs: Inlay[>..] = [];
    for hint in f.inlays {
        let label = f.labels[hint.start..hint.end];
        var glyph = hint;
        if !wrapped && !contains(label,'\t') && !contains(label,'\n') {
            glyph.columns = text_width(label);
            glyphs.push(glyph);
            continue;
        }
        var p = 0;
        while p < label.len {
            let next = hx::next_grapheme(label,p,true);
            let ch = hx::char_at(label,p);
            glyph.start = hint.start+p;
            glyph.end = hint.start+next;
            glyph.word = hx::char_is_word(ch);
            glyph.tab = ch == '\t';
            glyph.newline = ch == '\n' || label[p..next] == "\r\n";
            glyph.columns = hx::grapheme_width(label,p,0,4,next);
            if glyphs.len >= 131072 {
                glyph.end = hint.end;
                glyph.columns = text_width(label[p..]);
                glyph.tab = false;
                glyph.newline = false;
                glyphs.push(glyph);
                break;
            }
            glyphs.push(glyph);
            p = next;
        }
    }
    f.inlays.clear();
    f.inlays.append(glyphs);
}

// Sorted starts and a small active set avoid scanning all diagnostics and
// highlights for every visible grapheme, even in a heavily annotated file.
struct OverlayCursor {
    next: i64 = 0,
    end: i64 = 0,
    style: Style = Style {},
    active: Highlight[>..] = [],
}

fn overlay_at(state: OverlayCursor&, spans: const Highlight[:], pos: i64) -> Style {
    if pos < state.end { return state.style; }
    var n = 0;
    for h in state.active {
        if h.end > pos { state.active[n] = h; n += 1; }
    }
    state.active.pop_n(state.active.len - n);
    while state.next < spans.len && spans[state.next].start <= pos {
        let h = spans[state.next];
        if h.end > pos { state.active.push(h); }
        state.next += 1;
    }
    if state.active.len > 1 { sort(state.active) { a, b => a.order < b.order }; }
    state.style = Style {};
    state.end = if state.next < spans.len { spans[state.next].start } else { 0x7fffffffffffffff };
    for h in state.active {
        state.style = patch(state.style, h.style);
        state.end = min(state.end, h.end);
    }
    state.style
}

fn selection_at(text: const u8[:], ranges: const hx::Range[:], primary: i64, at: i64&,
                pos: i64, is_insert: bool, terminal_focused: bool, paint: const Paint&) -> Style {
    while at < ranges.len {
        let r = ranges[at];
        if hx::lo(r) > pos { break; }
        if hx::hi(r) <= pos && hx::lo(r) < pos { at += 1; continue; }
        let main = at == primary;
        if pos == hx::cursor(text, r) {
            if !main { return paint.cursor; }
            if paint.cursor_kind == BLOCK {
                if terminal_focused { return paint.primary_cursor; }
                return Style {};
            }
            if is_insert { return Style {}; }
        }
        if main { return paint.primary_selection; }
        return paint.selection;
    }
    Style {}
}
