// Port of helix-term/src/ui/text_decorations.rs and the selection overlays
// in editor.rs. Decorations are indexed by byte gaps in the original text.
// Virtual text never shifts a diagnostic or selection range.
namespace tui;
import std;
import core.selection;
import view.gutter;
import tui.buffer;
import tui.text;
import term.ui.color;

struct Paint {
    text: Style,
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

// An explicit empty style suppresses the fallback. In particular, primary
// cursors inherit ui.cursor.primary (or ui.cursor), never ui.cursor.insert.
fn cursor_style(theme: const Theme&, scope: const u8[:], fallback: Style) -> Style {
    let index = scope_exact(theme,scope);
    if index < 0 { return fallback; }
    theme.entries[index].style
}

fn document_paint(f: const Frame&, opts: const Options&, mode: const u8[:]) -> Paint {
    let kind = if mode == "insert" { opts.cursor_insert }
        else if mode == "select" { opts.cursor_select } else { opts.cursor_normal };
    let selection = get_style(f.theme, "ui.selection");
    let primary_selection = cursor_style(f.theme,"ui.selection.primary",selection);
    let fallback = if scope_index(f.theme,"ui.selection") < 0 { Style { add: REVERSED, .. } } else { selection };
    let base_cursor = cursor_style(f.theme,"ui.cursor",fallback);
    let primary = scope_index(f.theme,"ui.cursor.primary");
    let base_primary = if primary >= 0 { f.theme.entries[primary].style } else { base_cursor };
    let cursor = cursor_style(f.theme, if mode == "insert" { "ui.cursor.insert" }
        else if mode == "select" { "ui.cursor.select" } else { "ui.cursor.normal" },base_cursor);
    let primary_cursor = cursor_style(f.theme, if mode == "insert" { "ui.cursor.primary.insert" }
        else if mode == "select" { "ui.cursor.primary.select" } else { "ui.cursor.primary.normal" },base_primary);
    let text = get_style(f.theme, "ui.text");
    let whitespace = get_style(f.theme, "ui.virtual.whitespace");
    let guide = if scope_exact(f.theme,"ui.virtual.indent-guide") >= 0 {
        get_style(f.theme,"ui.virtual.indent-guide")
    } else { whitespace };
    Paint {
        text: text,
        selection: selection, primary_selection: primary_selection,
        cursor: cursor, primary_cursor: primary_cursor, cursor_kind: kind,
        match_bracket: get_style(f.theme, "ui.cursor.match"),
        guide: patch(text,guide),
        whitespace: whitespace,
        inlay: get_style(f.theme, "ui.virtual.inlay-hint"),
        type_hint: get_style(f.theme, "ui.virtual.inlay-hint.type"),
        parameter_hint: get_style(f.theme, "ui.virtual.inlay-hint.parameter")
    }
}

// EditorView::visible_selection_indices. Selections are normalized in
// document order. Include ranges crossing the first line and the cursor
// at EOF, where no following line contributes a nonempty interval.
fn visible_selection_indices(ranges: const hx::Range[:], start: i64, past: i64,
                             size: i64) -> i64,i64 {
    var low = 0;
    var high = ranges.len;
    while low < high {
        let mid = low+(high-low)/2;
        if hx::hi(ranges[mid]) < start { low = mid+1; }
        else { high = mid; }
    }
    let first = low;
    high = ranges.len;
    while low < high {
        let mid = low+(high-low)/2;
        let at = hx::lo(ranges[mid]);
        if at < past || (past == size && at == past) { low = mid+1; }
        else { high = mid; }
    }
    return first,low;
}

fn line_has_cursor(text: const u8[:], ranges: const hx::Range[:], start: i64, end: i64) -> bool {
    var lo = 0;
    var hi = ranges.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if hx::cursor(text, ranges[mid],true) < start { lo = mid + 1; }
        else { hi = mid; }
    }
    lo < ranges.len && hx::cursor(text, ranges[lo],true) <= end
}

// Document::build_diagnostic_snapshot and EditorView's overlay order.
// Tags replace the ordinary style on hints and information. Warnings and
// errors retain their own severity style over any matching tags.
fn diagnostic_kind(d: Diagnostic, kind: i64) -> bool {
    if kind == -1 { return d.unnecessary; }
    if kind == -2 { return d.deprecated; }
    if (d.unnecessary || d.deprecated) && (!d.level_present || d.severity > 2) { return false; }
    if kind == 0 { return !d.level_present; }
    d.level_present && d.severity == kind
}

fn diagnostic_overlays(theme: const Theme&, entries: const Diagnostic[:], out: Highlight[>..]&,
                       first: i64 = 0, past: i64 = 0x7fffffffffffffff) {
    if entries.len == 0 || first >= past { return; }
    // Starts are sorted, ends can overlap arbitrarily. Find the first
    // crossing range once for all severity layers.
    var low = 0;
    while low < entries.len && entries[low].end <= first { low += 1; }
    if low == entries.len || entries[low].start >= past { return; }
    var fallback = scope_exact(theme,"diagnostic");
    if fallback < 0 { fallback = scope_exact(theme,"ui.cursor"); }
    if fallback < 0 { fallback = scope_exact(theme,"ui.selection"); }
    for kind in [0,-1,-2,3,4,2,1] {
        var index = if kind == -1 { scope_exact(theme,"diagnostic.unnecessary") }
                    else if kind == -2 { scope_exact(theme,"diagnostic.deprecated") }
                    else if kind == 0 { fallback } else { scope_exact(theme,diagnostic_scope(kind)) };
        if index < 0 && kind >= 0 { index = fallback; }
        if index < 0 { continue; }
        let style = theme.entries[index].style;
        var previous = -1;
        for &d in entries[low..] {
            if d.start >= past { break; }
            if d.end <= first || d.start >= d.end || !diagnostic_kind(d,kind) { continue; }
            let a = max(first,d.start);
            let b = min(past,d.end);
            if previous >= 0 && a <= out[previous].end {
                out[previous].end = max(out[previous].end,b);
            } else {
                previous = out.len;
                out.push(Highlight { start: a, end: b, style: style, order: previous });
            }
        }
    }
}

fn prepare_annotations(f: Frame&, wrapped: bool = false) {
    if f.inlays.len > 0 {
        // Label offsets preserve the order of the annotation layers at
        // each source byte, including padding before and after the hints.
        var glyphs = true;
        var ordered = true;
        for &hint,i in f.inlays {
            if hint.columns == 0 { glyphs = false; }
            if i > 0 && f.inlays[i-1].pos > hint.pos { ordered = false; }
        }
        if !ordered { sort(f.inlays) { a, b => a.pos < b.pos || (a.pos == b.pos && a.start < b.start) }; }
        if !glyphs { prepare_inlays(f,wrapped); }
    }
    for i in 1..f.diagnostics.len {
        if f.diagnostics[i-1].start > f.diagnostics[i].start {
            sort(f.diagnostics) { a,b => a.start < b.start };
            break;
        }
    }
}

// Document references, links, colors and diagnostics do not affect
// line wrapping. Restrict their painting to the final formatted rows.
fn visible_overlays(f: Frame&, focused: bool, size: i64, first: i64, past: i64) {
    var keep = 0;
    for i in f.highlights.len {
        let h = f.highlights[i];
        if h.start >= past || h.end <= first || (!focused && h.order >= DOCUMENT_HIGHLIGHT_ORDER) { continue; }
        if keep < i {
            f.highlights[keep] = h;
            f.highlights[keep].order = h.order-(h.order%DOCUMENT_HIGHLIGHT_ORDER)+keep;
        }
        keep += 1;
    }
    f.highlights.pop_n(f.highlights.len-keep);
    color_overlays(f,size,first,past);
    diagnostic_overlays(f.theme,f.diagnostics,f.highlights,first,past);
    if f.highlights.len > 1 { sort(f.highlights) { a, b => a.start < b.start }; }
}

// Keep ordinary unwrapped hints compact. In wrapped views a label can
// span several rows, so expose the same graphemes as DocumentFormatter.
// The payload remains in the frame's label arena.
fn prepare_inlays(f: Frame&, wrapped: bool) {
    var glyphs: Inlay[>..] = [];
    for hint in f.inlays {
        if hint.columns > 0 { glyphs.push(hint); continue; }
        let label = f.labels[hint.start..hint.end];
        var glyph = hint;
        if !wrapped && !contains(label,'\t') && !contains(label,'\n') {
            glyph.columns = text_width(label);
            glyph.whitespace = trim(label).len == 0;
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
            glyph.whitespace = hx::char_is_whitespace(ch);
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
        if pos == hx::cursor(text,r,true) {
            if !main { return paint.cursor; }
            if paint.cursor_kind == BLOCK {
                if terminal_focused { return paint.primary_cursor; }
                return Style {};
            }
            // A terminal cursor has no selection to paint beyond EOF.
            // In insert mode its leading edge belongs to a reverse range
            // spanning more than one grapheme (e.g. after selecting a word).
            if pos == text.len || (is_insert && (r.head >= r.anchor ||
                hx::next_grapheme(text,r.head,true) == r.anchor)) { return Style {}; }
        }
        if main { return paint.primary_selection; }
        return paint.selection;
    }
    Style {}
}
