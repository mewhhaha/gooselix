// Port of helix-term/src/ui/document.rs. Paint visible graphemes and their
// cell mappings in order, preserving byte positions through tabs, wide
// clusters, wrapped rows, inlay hints and the selectable final EOF cell.
namespace tui;
import term.ui.color;
import term.ui.cursor_graphics;
import std;
import binary;
import core.chars;
import core.syntax.languages;
import core.graphemes;
import core.line_ending;
import core.selection;
import core.match_brackets;
import term.ui.formatter;
import term.ui.text_decorations;
import term.ui.text_decorations.diagnostics;
import view.gutter;
import view.wrap_indicator;

struct ViewContext {
    body: Rect,
    gutter: i64,
    left: i64,
    cursor: i64,
    current_row: i64,
    current_col: i64,
    matching: i64,
    focused: bool,
    primary: i64,
    insert: bool,
    paint: Paint,
    preview: bool = false,
    virtual_offset: i64 = -1,
}

fn decorate_line(f: Frame&, v: const ViewContext&, opts: const Options&,
                 row: VisualLine, y: i64, selected: bool) {
    let line = rect(v.body.x, y, v.body.width, 1);
    if selected && opts.cursorline {
        let key: const u8[:] = if row.line == v.current_row { "ui.cursorline.primary" }
            else { "ui.cursorline.secondary" };
        set_style(f, rect(line.x-v.gutter, y, line.width+v.gutter, 1), get_style(f.theme, key));
    }
    for bp in f.breakpoints {
        if !v.preview && bp.active && bp.line == row.line { set_style(f, line, get_style(f.theme, "ui.highlight.frameline")); }
    }
    if row.marker > 0 && row.prefix > v.left {
        let indent = row.prefix-row.marker;
        let x = line.x+indent-v.left;
        let visible = intersection(line, rect(x, y, row.marker, 1));
        draw_virtual(f, indicator_text(opts, f.layout_bytes), x, y, visible, row.start,
                     patch(v.paint.text, get_style(f.theme, "ui.virtual.wrap")), v.paint.whitespace,
                     INHERIT, indent, opts.tab_width);
    }
}

// Cursor columns use an explicit fallback to the corresponding cursor
// line style. All ranges participate, even those above the visible rows.
fn column_style(f: const Frame&, primary: bool) -> Style {
    let name = if primary { "ui.cursorcolumn.primary" } else { "ui.cursorcolumn.secondary" };
    if scope_exact(f.theme, name) >= 0 || scope_exact(f.theme, "ui.cursorcolumn") >= 0 {
        return get_style(f.theme, name);
    }
    get_style(f.theme, if primary { "ui.cursorline.primary" } else { "ui.cursorline.secondary" })
}

// A primary selection can move among thousands of otherwise unchanged
// cursors. Keep their clipped visual columns for unwrapped documents
// with no inline annotations. Signed heads distinguish forward ranges
// (the previous grapheme) from points and backward ranges.
const COLUMN_CACHE_LIMIT = 262144;

fn prepare_columns(cache: ColumnCache&, mask: u8[>..]&, text: const u8[:],
                   ranges: const hx::Range[:], primary: i64, left: i64,
                   width: i64, opts: const Options&) {
    let reuse = if cache.revision == opts.revision && cache.size == text.len &&
                   cache.tab_width == opts.tab_width && cache.left == left && cache.width == width
                { cache.entries.len } else { 0 };
    cache.revision = opts.revision;
    cache.size = text.len;
    cache.tab_width = opts.tab_width;
    cache.left = left;
    cache.width = width;
    cache.entries.resize(min(ranges.len, COLUMN_CACHE_LIMIT), ColumnEntry { head: 0, col: 0 });
    mask.clear();
    mask.resize(width, 0);
    var walk = CursorColumns {};
    for r, i in ranges {
        let head = if r.head > r.anchor { -1-r.head } else { r.head };
        var col = 0;
        if i < reuse && cache.entries[i].head == head { col = cache.entries[i].col; }
        else {
            col = next_cursor_column(walk, text, hx::cursor(text, r, true), width, left, opts, []);
            if i < cache.entries.len { cache.entries[i] = ColumnEntry { head: head, col: col }; }
        }
        let x = col-left;
        if x >= 0 && x < width {
            // Repeated application of a style is idempotent. The
            // primary can interrupt secondary styles on either side.
            mask[x] |= if i < primary { 1 } else if i == primary { 2 } else { 4 };
        }
    }
}


fn draw_cursor_columns(f: Frame&, v: const ViewContext&, text: const u8[:],
                       ranges: const hx::Range[:], opts: const Options&, mask: const u8[:]) {
    let primary = column_style(f, true);
    let secondary = column_style(f, false);
    if mask.len > 0 {
        for kind, x in mask {
            if kind == 0 { continue; }
            let stripe = rect(v.body.x+x, v.body.y, 1, v.body.height+1);
            if (kind&1) != 0 { set_style(f, stripe, secondary); }
            if (kind&2) != 0 { set_style(f, stripe, primary); }
            if (kind&4) != 0 { set_style(f, stripe, secondary); }
        }
        return;
    }
    let wrapped = wraps(v.body.width, opts);
    // Applying the same style to a column is idempotent. Remember the
    // last style, since a primary column can interrupt secondary ones.
    var painted: u8[>..] = [];
    if ranges.len > 4 { painted.resize(v.body.width, 0); }
    var walk = CursorColumns {};
    for r, i in ranges {
        let pos = hx::cursor(text, r, true);
        var col = v.current_col;
        if painted.len > 0 {
            col = next_cursor_column(walk, text, pos, v.body.width, v.left, opts, f.inlays);
        } else if wrapped || f.inlays.len > 0 {
            let line = hx::line_number(text, pos, opts.revision);
            let start = hx::line_pos(text, line, opts.revision);
            let end = visible_line_end(text, line, start, opts.revision);
            let row = seek_part(text, line, start, end, v.body.width, opts, f.inlays, -1, pos);
            col = column_in_row(text, row, pos, opts.tab_width, f.inlays);
        } else if i != v.primary {
            col = hx::visual_col(text, pos, opts.tab_width, opts.revision);
        }
        let x = v.body.x+col-v.left;
        if x >= v.body.x && x < right(v.body) {
            if painted.len > 0 {
                let kind: u8 = if i == v.primary { 1 } else { 2 };
                let slot = x-v.body.x;
                if painted[slot] == kind { continue; }
                painted[slot] = kind;
            }
            set_style(f, rect(x, v.body.y, 1, v.body.height+1), if i == v.primary { primary } else { secondary });
        }
    }
}

fn draw_rulers(f: Frame&, body: Rect, left: i64, opts: const Options&) {
    let bytes = if opts.ruler_language >= 0 { syntax::ruler_columns(opts.ruler_language) }
                else { layout_value(opts.layout, f.layout_bytes, LAYOUT_RULERS, bytes_of(opts.rulers)) };
    if bytes.len == 0 && opts.ruler <= 0 { return; }
    let ruler = scope_index(f.theme, "ui.virtual.ruler");
    let style = if ruler < 0 { Style { bg: INDEXED+1, .. } } else { f.theme.entries[ruler].style };
    let count = bytes.len/2;
    for i in count+1 {
        let n = if i == count { opts.ruler } else { binary::u16le(bytes, 2*i) as i64 };
        let x = body.x+n-1-left;
        if x >= body.x && x < right(body) { set_style(f, rect(x, body.y, 1, body.height), style); }
    }
}

// Virtual text patches each underlying cell. A cursor column may cross
// the wrap arrow without also crossing its padding.
fn draw_virtual(f: Frame&, text: const u8[:], x: i64, y: i64, line: Rect, source: i64,
                style: Style, whitespace: Style, color: i64 = INHERIT,
                offset: i64 = 0, tab_width: i64 = 4) {
    var p = 0;
    var at = x;
    while p < text.len && at < right(line) {
        let end = hx::next_grapheme(text, p, true);
        let width = hx::grapheme_width(text, p, at-x+offset, tab_width, end);
        let first = max(at, line.x);
        let past = min(at+width, right(line));
        let blank = text[p] == '\t' || text[p] == '\n' || text[p..end] == "\r\n";
        // A wide grapheme cut at the left edge leaves only its style.
        if first < past && (at+width <= right(line) || blank) {
            let patched = if color == INHERIT && hx::char_is_whitespace(hx::char_at(text, p)) { patch(style, whitespace) }
                          else { style };
            if blank || first > at {
                for j in first..past { put(f, j, y, " ", 1, patch(cell_at(f, j, y).style, patched), source); }
            } else {
                let base = patch(cell_at(f, at, y).style, patched);
                put(f, at, y, text[p..end], width, if color == INHERIT { base } else { color_swatch(base, color) }, source);
            }
        }
        at += width;
        p = end;
    }
}

fn has_label(hints: const Inlay[:], p: i64) -> bool {
    for h in hints {
        if h.pos != p { break; }
        if h.kind == InlayKind.JumpLabel { return true; }
    }
    false
}

// Paint guides after the row. The first non-whitespace grapheme sets
// the level, including virtual wrap indicators. A whitespace-only row
// inherits the preceding visible row's level.
fn draw_indent_guides(f: Frame&, v: const ViewContext&, opts: const Options&,
                      y: i64, level: i64, width: i64) {
    let first = (v.left+width-1)/width + opts.indent_skip_levels;
    let past = min(level/width, (v.left+v.body.width+width-1)/width);
    if first >= past { return; }
    let cells = hx::unicode_span_width(opts.indent_character, 0, opts.indent_character.len);
    if cells == 0 { return; }
    for i in first..past {
        let x = v.body.x + i*width-v.left;
        if x+cells > right(v.body) { break; }
        let cell = cell_at(f, x, y);
        put(f, x, y, opts.indent_character, cells, patch(cell.style, v.paint.guide), cell.source);
    }
}

// A line of spaces continues the previous indent, even if it overflows
// the viewport. Cache the first nonblank byte beyond the screen so an
// ordinary cursor move need not rescan a very long, empty line.
struct IndentTail {
    revision: i64 = -1, start: i64 = 0, end: i64 = 0, nonblank: i64 = 0,
}
var indent_tails: IndentTail[64] = [IndentTail {};64];

fn indent_tail(text: const u8[:], row: VisualLine, start: i64, revision: i64) -> i64 {
    let slot = row.line % indent_tails.len;
    let old = indent_tails[slot];
    if revision >= 0 && revision == old.revision && old.end == row.line_end &&
       old.start <= start && start <= old.nonblank { return old.nonblank; }
    var p = start;
    while p < row.line_end {
        if p+8 <= row.line_end {
            let run = binary::u64le(text, p);
            if run == 0x2020202020202020 || run == 0x0909090909090909 { p += 8; continue; }
        }
        if !hx::char_is_whitespace(hx::char_at(text, p)) { break; }
        p = hx::next_grapheme(text, p, true);
    }
    if revision >= 0 && p-start > 1024 {
        indent_tails[slot] = IndentTail { revision: revision, start: start, end: row.line_end, nonblank: p };
    }
    p
}

fn clipped_indent(text: const u8[:], row: VisualLine, start: i64, column: i64, limit: i64,
                  opts: const Options&, hints: const Inlay[:], first: i64, previous: i64) -> i64 {
    var end = indent_tail(text, row, start, opts.revision);
    var visible = end < row.line_end;
    for &hint in hints[first..] {
        if hint.pos > end { break; }
        if !hint.whitespace { end = hint.pos; visible = true; break; }
    }
    if !visible { return previous; }
    // Measure only as far as the rightmost possible guide.
    var col = column;
    var p = start;
    var i = first;
    while col < limit && p < end {
        col += inlay_width(hints, i, p, col, opts.tab_width);
        let next = hx::next_grapheme(text, p, true);
        col += source_width(text, p, col, opts.tab_width, next, hints, i);
        p = next;
    }
    col
}

fn draw_tab(f: Frame&, view: const ViewContext&, opts: const Options&, overlay: Style,
            x: i64, y: i64, width: i64, pos: i64) {
    let markers = show_whitespace(opts, 3);
    for at in max(view.body.x, x)..min(right(view.body), x + width) {
        let style = patch(cell_at(f, at, y).style, overlay);
        if markers {
            let id = if at == x { 3 } else { 5 };
            put(f, at, y, opts.whitespace_characters[id], 1, style, pos);
        } else { put(f, at, y, " ", 1, style, pos); }
    }
}

fn graphical_cursor(f: Frame&, opts: const Options&, v: const ViewContext&, x: i64, y: i64,
                    width: i64, style: Style) -> Style {
    let resolved = patch(style, v.paint.primary_cursor);
    let fg = if resolved.fg >= 0 { resolved.fg } else if f.base.fg >= 0 { f.base.fg } else { INDEXED+15 };
    let bg = if resolved.bg >= 0 { resolved.bg } else if f.base.bg >= 0 { f.base.bg } else { INDEXED };
    let reversed = (resolved.add & REVERSED) != 0;
    var rgb = if reversed { fg } else { bg };
    let foreground = if reversed { bg } else { fg };
    let i = scope_exact(f.theme, "ui.cursor.smear");
    if i >= 0 {
        let smear = f.theme.entries[i].style;
        if smear.bg >= 0 { rgb = smear.bg; }
        else if smear.fg >= 0 { rgb = smear.fg; }
    }
    let target = cursor_target(opts, v.body, x, y, v.paint.cursor_kind, width, rgb);
    if target.rgb < 0 { return style; }
    set_cursor(f, x, y, CursorShape.Hidden);
    f.cursor_target = target;
    var result = style;
    if v.paint.cursor_kind == CursorShape.Block {
        // Kitty z=-1 places the image between the glyph and its cell background.
        if (style.add & REVERSED) != 0 { result.bg = foreground; }
        else { result.fg = foreground; }
    }
    return result;
}

// The styles of characters and blanks from some byte to `end`, without the
// style of the cells below them.
struct Layers { characters: Style = Style {}, blanks: Style = Style {}, end: i64 = -1 }

// Where the cursors over the layers of a pane stand while it is drawn.
root struct LayerCursors {
    syntax: OverlayCursor = OverlayCursor {},
    overlay: OverlayCursor = OverlayCursor {},
    selection: i64 = 0,
}

fn layers_at(f: const Frame&, text: const u8[:], ranges: const hx::Range[:], primary: i64,
             v: const ViewContext&, at: LayerCursors&, pos: i64) -> Layers {
    var end = text.len;
    if v.focused {
        for special in [v.cursor, v.matching] {
            if special == pos { return Layers { end: pos, .. }; }
            if special > pos { end = min(end, special); }
        }
    }
    var style = v.paint.text;
    if f.syntax_spans.len > 0 {
        style = patch(style, overlay_at(at.syntax, f.syntax_spans, pos));
        end = min(end, at.syntax.end);
    }
    var blank = patch(style, v.paint.whitespace);
    if !v.preview && f.highlights.len > 0 {
        let overlay = overlay_at(at.overlay, f.highlights, pos);
        style = patch(style, overlay);
        blank = patch(blank, overlay);
        end = min(end, at.overlay.end);
    }
    if v.focused {
        let selected, past = selection_at(text, ranges, primary, at.selection, pos, v.insert, f.terminal_focused, v.paint);
        style = patch(style, selected);
        blank = patch(blank, selected);
        end = min(end, past);
    }
    Layers { characters: style, blanks: blank, end: end }
}

// Draws the printable ASCII characters of text[start..end], up to the first
// one that needs more care, and returns where that is.
fn draw_ascii(f: Frame&, text: const u8[:], start: i64, end: i64, x: i64, y: i64,
              layers: const Layers&, visible_blanks: bool) -> i64 {
    if !inside(f.bounds, x, y) { return start; }
    let past = min(end, start+f.bounds.width-x);
    let row = y*f.bounds.width+x-start;
    var below = f.cells[row+start].style;
    var character = patch(below, layers.characters);
    var blank = patch(below, layers.blanks);
    for p in start..past {
        let ch = text[p];
        if ch < ' ' || ch > '~' || (ch == ' ' && visible_blanks) || (p+1 < text.len && text[p+1] >= 128) { return p; }
        let cell .= f.cells[row+p];
        if cell.width == 0 { f.overlapped = true; }
        if cell.style != below {
            below = cell.style;
            character = patch(below, layers.characters);
            blank = patch(below, layers.blanks);
        }
        cell = Cell { style: if ch == ' ' { blank } else { character }, glyph: ch, source: p as i32, .. };
    }
    past
}

fn draw_document(f: Frame&, text: const u8[:], selections: const hx::Range[:],
                 rows: const VisualLine[:], v: const ViewContext&, opts: const Options&,
                 expanded: bool = true, columns: const u8[:] = "") {
    var at = LayerCursors {};
    var layers = Layers {};
    let visible_blanks = show_whitespace(opts, 0);
    let indent = max(1, if opts.indent_width > 0 { opts.indent_width } else { opts.tab_width });
    var indent_level = 0;
    var diagnostics = DiagnosticLayout {};
    if v.focused && opts.cursorcolumn { draw_cursor_columns(f, v, text, selections, opts, columns); }
    if !v.preview { draw_rulers(f, v.body, v.left, opts); }
    var first = 0;
    var past = selections.len;
    if v.focused && selections.len > 8 && rows.len > 0 {
        first, past = visible_selection_indices(selections, rows[0].line_start,
            min(text.len, rows[rows.len-1].line_end+1), text.len+opts.unseen);
    }
    let ranges = selections[first..past];
    let primary = v.primary-first;
    if !v.preview {
        measure_diagnostics(diagnostics, f, text, rows, v.body, v.left, v.cursor, v.focused, opts, expanded, v.virtual_offset);
        if v.virtual_offset >= 0 { diagnostics.skip = v.virtual_offset; }
    }
    var next_y = v.body.y-diagnostics.skip;
    for row, i in rows {
        if next_y >= bottom(v.body) { break; }
        let y = next_y;
        let note = if i < diagnostics.lines.len { diagnostics.lines[i] } else { DiagnosticLine {} };
        next_y += note.height+1;
        if y < v.body.y {
            draw_diagnostics(f, diagnostics, note, v.body, v.gutter, y, 0, opts.diagnostics);
            continue;
        }
        let selected = !v.preview && (v.focused || v.gutter > 0) &&
                       line_has_cursor(text, ranges, row.line_start, row.line_end);
        decorate_line(f, v, opts, row, y, selected && v.focused);
        if v.gutter > 0 {
            gutter(f, rect(v.body.x-v.gutter, y, v.gutter, 1), GutterRow {
                line: row.line, current: v.current_row, selected: selected,
                first: row.part == 0 || (i == 0 && row.start < row.end), empty_last: row.line_start == text.len,
                relative: opts.relative && !v.insert, code_action: opts.code_action_hint,
                focused: v.focused && f.terminal_focused,
            }, layout_value(opts.layout, f.layout_bytes, LAYOUT_GUTTERS, opts.gutters));
        }
        var col = row.prefix;
        var p = row.start;
        var leading = opts.indent_guides && row.leading;
        if !row.leading { indent_level = 0; }
        if leading && row.marker > 0 {
            var col = row.prefix-row.marker;
            var j = 0;
            let indicator = indicator_text(opts, f.layout_bytes);
            while j < indicator.len && col < row.prefix {
                if !hx::char_is_whitespace(hx::char_at(indicator, j)) {
                    indent_level = col;
                    leading = false;
                    break;
                }
                let after = hx::next_grapheme(indicator, j, true);
                col += hx::grapheme_width(indicator, j, col, opts.tab_width, after);
                j = after;
            }
        }
        var hint = if v.preview { f.inlays.len } else { row_hints(f.inlays, row) };
        let hint_end = if row.hint_end >= 0 { row.hint_end } else { f.inlays.len };
        // A click in virtual text resolves to the preceding document
        // grapheme on the row, or to the first one if there is none yet.
        var previous = p;
        while (p < row.end || hint < row.hint_end) && col < v.left + v.body.width {
            var replacement = -1;
            while hint < hint_end && f.inlays[hint].pos <= p {
                let h = f.inlays[hint];
                if h.pos == p {
                    if leading && !h.newline && !h.whitespace {
                        indent_level = col;
                        leading = false;
                    }
                    if h.kind == InlayKind.JumpLabel {
                        replacement = hint;
                        hint += 1;
                        continue;
                    }
                    let hint_x = v.body.x + col - v.left;
                    var hint_style = match h.kind {
                        Type => v.paint.type_hint,
                        Parameter => v.paint.parameter_hint,
                        Other => v.paint.inlay,
                        Padding, JumpLabel => Style {},
                    };
                    if h.color != INHERIT {
                        // Swatches and padding inherit the style at their
                        // reference byte, including selections and overlays.
                        hint_style = overlay_at(at.syntax, f.syntax_spans, p);
                        if has_label(f.inlays[hint..hint_end], p) { hint_style = patch(hint_style, v.paint.jump_label); }
                        hint_style = patch(hint_style, overlay_at(at.overlay, f.highlights, p));
                        if v.focused {
                            let selected, _ = selection_at(text, ranges, primary, at.selection, p,
                                                           v.insert, f.terminal_focused, v.paint);
                            hint_style = patch(hint_style, selected);
                            if p == v.matching { hint_style = patch(hint_style, v.paint.match_bracket); }
                        }
                    }
                    draw_virtual(f, f.labels[h.start..h.end], hint_x, y, v.body, previous,
                                 patch(v.paint.text, hint_style), v.paint.whitespace, h.color, col, opts.tab_width);
                    col += hint_width(h, col, opts.tab_width);
                }
                hint += 1;
            }
            if p >= row.end { break; }
            let x = v.body.x + col - v.left;
            if replacement < 0 && col >= v.left {
                if p >= layers.end { layers = layers_at(f, text, ranges, primary, v, at, p); }
                var end = min(layers.end, row.line_end);
                end = min(end, min(row.end, p+right(v.body)-x));
                if hint < hint_end { end = min(end, f.inlays[hint].pos); }
                if p < end {
                    let next = draw_ascii(f, text, p, end, x, y, layers, visible_blanks);
                    if next > p {
                        if leading {
                            var i = p;
                            while i < next && text[i] == ' ' { i += 1; }
                            if i < next {
                                indent_level = col+i-p;
                                leading = false;
                            }
                        }
                        col += next-p;
                        previous = next-1;
                        p = next;
                        continue;
                    }
                }
            }
            let newline = p == row.line_end;
            if leading && !newline && !hx::char_is_whitespace(hx::char_at(text, p)) {
                indent_level = col;
                leading = false;
            }
            let next = if newline { row.end } else { hx::next_grapheme(text, p, true) };
            let width = if newline { 1 }
                        else if replacement >= 0 { hint_width(f.inlays[replacement], col, opts.tab_width) }
                        else { hx::grapheme_width(text, p, col, opts.tab_width, next) };
            if x + width > v.body.x && x < right(v.body) {
                let base = cell_at(f, max(v.body.x, x), y).style;
                // Syntax starts at ui.text. Line and column styles are
                // already on the surface, and may differ across a tab.
                var style = v.paint.text;
                if f.syntax_spans.len != 0 { style = patch(style, overlay_at(at.syntax, f.syntax_spans, p)); }
                if newline || hx::char_is_whitespace(hx::char_at(text, p)) {
                    style = patch(style, v.paint.whitespace);
                }
                if replacement >= 0 { style = patch(style, v.paint.jump_label); }
                if !v.preview && f.highlights.len != 0 { style = patch(style, overlay_at(at.overlay, f.highlights, p)); }
                if v.focused {
                    let original = style;
                    let selected, _ = selection_at(text, ranges, primary, at.selection, p,
                                                   v.insert, f.terminal_focused, v.paint);
                    style = patch(style, selected);
                    if p == v.matching { style = patch(style, v.paint.match_bracket); }
                    if p == v.cursor {
                        var kind = v.paint.cursor_kind;
                        if kind == CursorShape.Block { kind = if f.terminal_focused { CursorShape.Hidden } else { CursorShape.Underline }; }
                        set_cursor(f, max(v.body.x, x), y, kind);
                        if opts.cursor_smear && f.terminal_focused {
                            let under = patch(base, if v.paint.cursor_kind == CursorShape.Block { original } else { style });
                            // Tabs are drawn as separate cells. A clipped
                            // wide grapheme is also replaced by spaces.
                            let cells = if (!newline && text[p] == '\t') || x < v.body.x ||
                                           x + width > right(v.body) { 1 } else { width };
                            let cell = graphical_cursor(f, opts, v, max(v.body.x, x), y, cells, under);
                            if f.cursor_target.rgb >= 0 {
                                f.cursor_target.ordinary = patch(base, style);
                                style = cell;
                            }
                        }
                    }
                }
                let overlay_style = style;
                style = patch(base, style);
                if newline {
                    if show_whitespace(opts, 4) && p < text.len {
                        put(f, x, y, opts.whitespace_characters[4], 1, style, p);
                    } else { put(f, x, y, " ", 1, style, p); }
                } else if text[p] == '\t' {
                    draw_tab(f, v, opts, overlay_style, x, y, width, p);
                } else if x < v.body.x || x + width > right(v.body) {
                    // A cropped wide grapheme never paints half a glyph.
                    // TextRenderer patches its visible tail only when it
                    // starts to the left of the window. Retain the source
                    // byte at both edges so a click still reaches the text.
                    for j in max(x, v.body.x)..min(x + width, right(v.body)) {
                        let cell = cell_at(f, j, y).style;
                        let style = if x < v.body.x { patch(cell, overlay_style) } else { cell };
                        put(f, j, y, " ", 1, style, p);
                    }
                } else if replacement >= 0 {
                    let h = f.inlays[replacement];
                    put(f, x, y, f.labels[h.start..h.end], width, style, p);
                } else if text[p..next] == " " || text[p..next] == " " || text[p..next] == " " {
                    let id = if text[p] == ' ' { 0 } else if text[p] == 0xc2 { 1 } else { 2 };
                    if show_whitespace(opts, id) {
                        put(f, x, y, opts.whitespace_characters[id], 1, style, p);
                    } else { put(f, x, y, " ", 1, style, p); }
                } else {
                    put(f, x, y, text[p..next], width, style, p);
                }
            }
            col += width;
            previous = p;
            p = next;
        }
        if opts.indent_guides {
            if leading && row.hint_end < 0 && p < row.line_end && col >= v.left+v.body.width {
                let limit = (v.left+v.body.width+indent-1)/indent*indent;
                indent_level = clipped_indent(text, row, p, col, limit, opts, f.inlays, hint, indent_level);
            }
            draw_indent_guides(f, v, opts, y, indent_level, indent);
        }
        if note.height > 0 || note.eol >= 0 {
            draw_diagnostics(f, diagnostics, note, v.body, v.gutter, y, col-v.left, opts.diagnostics);
        }
        if !v.preview {
            // Mouse targeting on a virtual or wrapped row must never fall
            // back to a logical row inferred from the physical screen.
            let line_start = y*f.bounds.width;
            if row.start == row.end {
                for x in v.body.x-v.gutter..right(v.body) {
                    f.cells[line_start+x].source = virtual_source(row.start);
                }
                continue;
            }
            let trailing = if row.end > row.line_end { row.line_end }
                else { hx::prev_grapheme(text, row.end) };
            for x in v.body.x-v.gutter..v.body.x { f.cells[line_start+x].source = row.line_start as i32; }
            for x in v.body.x..right(v.body) {
                let cell .= f.cells[line_start+x];
                if cell.source < 0 { cell.source = (if x < v.body.x+row.prefix-v.left { row.start }
                    else { trailing }) as i32; }
            }
        }
    }
}
