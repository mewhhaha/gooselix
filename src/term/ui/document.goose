// Port of helix-term/src/ui/document.rs. Paint visible graphemes and their
// cell mappings in order, preserving byte positions through tabs, wide
// clusters, wrapped rows, inlay hints and the selectable final EOF cell.
namespace tui;
import term.ui.color;
import term.ui.cursor_graphics;
import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.selection;
import core.match_brackets;
import term.ui.formatter;
import term.ui.text_decorations;
import term.ui.text_decorations.diagnostics;
import view.gutter;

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
        set_style(f,rect(line.x-v.gutter,y,line.width+v.gutter,1),get_style(f.theme,key));
    }
    for bp in f.breakpoints {
        if !v.preview && bp.active && bp.line == row.line { set_style(f, line, get_style(f.theme, "ui.highlight.frameline")); }
    }
    if row.prefix > 0 && row.part > 0 && opts.wrap_indicator.len > 0 {
        let width = min(row.prefix,text_width(opts.wrap_indicator));
        let x = line.x+row.prefix-width;
        draw_virtual(f,opts.wrap_indicator,x,y,rect(x,y,width,1),row.start,
                     patch(v.paint.text,get_style(f.theme,"ui.virtual.wrap")),v.paint.whitespace);
    }
}

// Cursor columns use an explicit fallback to the corresponding cursor
// line style. All ranges participate, even those above the visible rows.
fn column_style(f: const Frame&, primary: bool) -> Style {
    let name = if primary { "ui.cursorcolumn.primary" } else { "ui.cursorcolumn.secondary" };
    if scope_exact(f.theme,name) >= 0 || scope_exact(f.theme,"ui.cursorcolumn") >= 0 {
        return get_style(f.theme,name);
    }
    get_style(f.theme,if primary { "ui.cursorline.primary" } else { "ui.cursorline.secondary" })
}

fn draw_cursor_columns(f: Frame&, v: const ViewContext&, text: const u8[:],
                       ranges: const hx::Range[:], opts: const Options&) {
    let primary = column_style(f,true);
    let secondary = column_style(f,false);
    let wrapped = wraps(v.body.width,opts);
    // Applying the same style to a column is idempotent. Remember the
    // last style, since a primary column can interrupt secondary ones.
    var painted: u8[>..] = [];
    if ranges.len > 4 { painted.resize(v.body.width,0); }
    var previous = 0;
    var previous_col = 0;
    for r,i in ranges {
        let pos = hx::cursor(text,r);
        var col = v.current_col;
        if wrapped || f.inlays.len > 0 {
            let line = hx::line_number(text,pos,opts.revision);
            let start = hx::line_pos(text,line,opts.revision);
            let end = visible_line_end(text,line,start,opts.revision);
            let row = seek_part(text,line,start,end,v.body.width,opts,f.inlays,-1,pos);
            col = column_in_row(text,row,pos,opts.tab_width,f.inlays);
        } else if i != v.primary && painted.len > 0 {
            // In document order each gap only needs one backwards line
            // search. Resume on the same line with its tab stop intact.
            if previous > pos { previous = 0; previous_col = 0; }
            var p = previous + hx::line_start(text[previous..pos],pos-previous);
            col = if p == previous { previous_col } else { 0 };
            while p < pos && col < v.left+v.body.width {
                let after = hx::next_grapheme(text,p,true);
                col += hx::grapheme_width(text,p,col,opts.tab_width,after);
                p = after;
            }
        } else if i != v.primary {
            col = hx::visual_col(text,pos,opts.tab_width,opts.revision);
        }
        previous = pos;
        previous_col = col;
        let x = v.body.x+col-v.left;
        if x >= v.body.x && x < right(v.body) {
            if painted.len > 0 {
                let kind: u8 = if i == v.primary { 1 } else { 2 };
                let slot = x-v.body.x;
                if painted[slot] == kind { continue; }
                painted[slot] = kind;
            }
            set_style(f,rect(x,v.body.y,1,v.body.height+1),if i == v.primary { primary } else { secondary });
        }
    }
}

fn draw_rulers(f: Frame&, body: Rect, left: i64, opts: const Options&) {
    if opts.rulers.len == 0 && opts.ruler <= 0 { return; }
    var style = get_style(f.theme,"ui.virtual.ruler");
    if style == (Style {}) { style.bg = INDEXED+1; }
    for i in opts.rulers.len+1 {
        let n = if i == opts.rulers.len { opts.ruler } else { opts.rulers[i] as i64 };
        let x = body.x+n-1-left;
        if x >= body.x && x < right(body) { set_style(f,rect(x,body.y,1,body.height),style); }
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
        let end = hx::next_grapheme(text,p,true);
        let width = hx::grapheme_width(text,p,at-x+offset,tab_width,end);
        if at >= line.x && at + width <= right(line) {
            let base = patch(cell_at(f,at,y).style,style);
            let paint = if color != INHERIT { color_swatch(base,color) }
                        else if hx::char_is_whitespace(hx::char_at(text,p)) { patch(base,whitespace) }
                        else { base };
            if text[p] == '\t' || text[p] == '\n' || text[p..end] == "\r\n" {
                for j in width { put(f,at+j,y," ",1,paint,source); }
            } else { put(f,at,y,text[p..end],width,paint,source); }
        }
        at += width;
        p = end;
    }
}

// Paint guides after the row. The first non-whitespace grapheme sets
// the level, including virtual wrap indicators. A whitespace-only row
// inherits the preceding visible row's level.
fn draw_indent_guides(f: Frame&, v: const ViewContext&, opts: const Options&,
                      y: i64, level: i64, width: i64) {
    let first = (v.left+width-1)/width + opts.indent_skip_levels;
    let past = min(level/width,(v.left+v.body.width+width-1)/width);
    for i in first..past {
        let x = v.body.x + i*width-v.left;
        let cell = cell_at(f,x,y);
        put(f,x,y,opts.indent_character,1,patch(cell.style,v.paint.guide),cell.source);
    }
}

fn draw_tab(f: Frame&, view: const ViewContext&, opts: const Options&, overlay: Style,
            x: i64, y: i64, width: i64, pos: i64) {
    let markers = show_whitespace(opts,3);
    for at in max(view.body.x, x)..min(right(view.body), x + width) {
        let style = patch(cell_at(f,at,y).style,overlay);
        if markers {
            let id = if at == x { 3 } else { 5 };
            put(f,at,y,opts.whitespace_characters[id],1,style,pos);
        } else { put(f,at,y," ",1,style,pos); }
    }
}

fn graphical_cursor(f: Frame&, opts: const Options&, v: const ViewContext&, x: i64, y: i64,
                    width: i64, style: Style) -> Style {
    let resolved = patch(style,v.paint.primary_cursor);
    let fg = if resolved.fg >= 0 { resolved.fg } else if f.base.fg >= 0 { f.base.fg } else { 0xffffff };
    let bg = if resolved.bg >= 0 { resolved.bg } else if f.base.bg >= 0 { f.base.bg } else { 0 };
    let reversed = (resolved.add & REVERSED) != 0;
    var rgb = if reversed { fg } else { bg };
    let foreground = if reversed { bg } else { fg };
    let i = scope_exact(f.theme,"ui.cursor.smear");
    if i >= 0 {
        let smear = f.theme.entries[i].style;
        if smear.bg >= 0 { rgb = smear.bg; }
        else if smear.fg >= 0 { rgb = smear.fg; }
    }
    let target = cursor_target(opts,v.body,x,y,v.paint.cursor_kind,width,rgb);
    if target.rgb < 0 { return style; }
    set_cursor(f,x,y,NO_CURSOR);
    f.cursor_target = target;
    var result = style;
    if v.paint.cursor_kind == BLOCK {
        // Kitty z=-1 places the image between the glyph and its cell background.
        if (style.add & REVERSED) != 0 { result.bg = foreground; }
        else { result.fg = foreground; }
    }
    return result;
}

fn draw_document(f: Frame&, text: const u8[:], selections: const hx::Range[:],
                 rows: const VisualLine[:], v: const ViewContext&, opts: const Options&,
                 expanded: bool = true) {
    var selection = 0;
    var overlay = OverlayCursor {};
    var syntax_cursor = OverlayCursor {};
    let indent = max(1, if opts.indent_width > 0 { opts.indent_width } else { opts.tab_width });
    var indent_level = 0;
    var diagnostics = DiagnosticLayout {};
    if v.focused && opts.cursorcolumn { draw_cursor_columns(f,v,text,selections,opts); }
    var first = 0;
    var past = selections.len;
    if v.focused && selections.len > 8 && rows.len > 0 {
        first,past = visible_selection_indices(selections,rows[0].line_start,
            min(text.len,rows[rows.len-1].line_end+1),text.len);
    }
    let ranges = selections[first..past];
    let primary = v.primary-first;
    if !v.preview {
        measure_diagnostics(diagnostics,f,text,rows,v.body,v.left,v.cursor,v.focused,opts,expanded,v.virtual_offset);
        if v.virtual_offset >= 0 { diagnostics.skip = v.virtual_offset; }
    }
    var next_y = v.body.y-diagnostics.skip;
    for row, i in rows {
        if next_y >= bottom(v.body) { break; }
        let y = next_y;
        let note = if i < diagnostics.lines.len { diagnostics.lines[i] } else { DiagnosticLine {} };
        next_y += note.height+1;
        if y < v.body.y {
            draw_diagnostics(f,diagnostics,note,v.body,v.gutter,y,0,opts.diagnostics);
            continue;
        }
        let selected = v.focused && line_has_cursor(text, ranges, row.line_start, row.line_end);
        decorate_line(f, v, opts, row, y, selected);
        if v.gutter > 0 {
            gutter(f, rect(v.body.x - v.gutter,y,v.gutter,1),row.line,v.current_row,
                selected && f.terminal_focused,row.part == 0 || (i == 0 && row.start < row.end),
                row.line_start == text.len,
                opts.relative && !v.insert && v.focused,opts.gutters,v.focused && opts.code_action_hint);
        }
        var col = row.prefix;
        var p = row.start;
        var leading = opts.indent_guides && row.leading;
        if !row.leading { indent_level = 0; }
        if leading && row.part > 0 && opts.wrap_indicator.len > 0 {
            let width = text_width(opts.wrap_indicator);
            var col = max(0,row.prefix-width);
            var j = 0;
            while j < opts.wrap_indicator.len {
                if !hx::char_is_whitespace(hx::char_at(opts.wrap_indicator,j)) {
                    indent_level = col;
                    leading = false;
                    break;
                }
                let after = hx::next_grapheme(opts.wrap_indicator,j,true);
                col += hx::grapheme_width(opts.wrap_indicator,j,col,opts.tab_width,after);
                j = after;
            }
        }
        var hint = if v.preview { f.inlays.len } else { row_hints(f.inlays,row) };
        let hint_end = if row.hint_end >= 0 { row.hint_end } else { f.inlays.len };
        // A click in virtual text resolves to the preceding document
        // grapheme on the row, or to the first one if there is none yet.
        var previous = p;
        while (p < row.end || hint < row.hint_end) && col < v.left + v.body.width {
            while hint < hint_end && f.inlays[hint].pos <= p {
                let h = f.inlays[hint];
                if h.pos == p {
                    if leading && trim(f.labels[h.start..h.end]).len > 0 {
                        indent_level = col;
                        leading = false;
                    }
                    let hint_x = v.body.x + col - v.left;
                    var hint_style = if h.kind < 0 { Style {} }
                                     else if h.kind == 1 { v.paint.type_hint }
                                     else if h.kind == 2 { v.paint.parameter_hint }
                                     else { v.paint.inlay };
                    if h.color != INHERIT {
                        // Swatches and padding inherit the style at their
                        // reference byte, including selections and overlays.
                        hint_style = overlay_at(syntax_cursor,f.syntax_spans,p);
                        hint_style = patch(hint_style,overlay_at(overlay,f.highlights,p));
                        if v.focused {
                            hint_style = patch(hint_style,selection_at(text,ranges,primary,
                                selection,p,v.insert,f.terminal_focused,v.paint));
                            if p == v.matching { hint_style = patch(hint_style,v.paint.match_bracket); }
                        }
                    }
                    draw_virtual(f,f.labels[h.start..h.end],hint_x,y,v.body,previous,
                                 patch(v.paint.text,hint_style),v.paint.whitespace,h.color,col,opts.tab_width);
                    col += hint_width(h,col,opts.tab_width);
                }
                hint += 1;
            }
            if p >= row.end { break; }
            let x = v.body.x + col - v.left;
            let newline = p == row.line_end;
            if leading && !newline && !hx::char_is_whitespace(hx::char_at(text,p)) {
                indent_level = col;
                leading = false;
            }
            let next = if newline { row.end } else { hx::next_grapheme(text,p,true) };
            let width = if newline { 1 } else { hx::grapheme_width(text,p,col,opts.tab_width,next) };
            if x + width > v.body.x && x < right(v.body) {
                let base = cell_at(f, max(v.body.x, x), y).style;
                // Syntax starts at ui.text. Line and column styles are
                // already on the surface, and may differ across a tab.
                var style = v.paint.text;
                if f.syntax_spans.len != 0 { style = patch(style, overlay_at(syntax_cursor, f.syntax_spans, p)); }
                if newline || hx::char_is_whitespace(hx::char_at(text,p)) {
                    style = patch(style,v.paint.whitespace);
                }
                if !v.preview && f.highlights.len != 0 { style = patch(style, overlay_at(overlay, f.highlights, p)); }
                if v.focused {
                    let original = style;
                    style = patch(style, selection_at(text, ranges, primary, selection, p,
                        v.insert, f.terminal_focused, v.paint));
                    if p == v.matching { style = patch(style, v.paint.match_bracket); }
                    if p == v.cursor {
                        var kind = v.paint.cursor_kind;
                        if kind == BLOCK { kind = if f.terminal_focused { NO_CURSOR } else { UNDERLINE }; }
                        set_cursor(f, max(v.body.x, x), y, kind);
                        if opts.cursor_smear && f.terminal_focused {
                            let under = patch(base,if v.paint.cursor_kind == BLOCK { original } else { style });
                            // Tabs are drawn as separate cells. A clipped
                            // wide grapheme is also replaced by spaces.
                            let cells = if (!newline && text[p] == '\t') || x < v.body.x ||
                                           x + width > right(v.body) { 1 } else { width };
                            let cell = graphical_cursor(f,opts,v,max(v.body.x,x),y,cells,under);
                            if f.cursor_target.rgb >= 0 {
                                f.cursor_target.ordinary = patch(base,style);
                                style = cell;
                            }
                        }
                    }
                }
                let overlay_style = style;
                style = patch(base,style);
                if newline {
                    if show_whitespace(opts,4) && p < text.len {
                        put(f,x,y,opts.whitespace_characters[4],1,style,p);
                    } else { put(f, x, y, " ", 1, style, p); }
                } else if text[p] == '\t' {
                    draw_tab(f,v,opts,overlay_style,x,y,width,p);
                } else if x < v.body.x || x + width > right(v.body) {
                    for j in max(x,v.body.x)..min(x + width,right(v.body)) {
                        put(f, j, y, " ", 1, patch(cell_at(f,j,y).style,overlay_style), p);
                    }
                } else if text[p..next] == " " || text[p..next] == " " || text[p..next] == " " {
                    let id = if text[p] == ' ' { 0 } else if text[p] == 0xc2 { 1 } else { 2 };
                    if show_whitespace(opts,id) {
                        put(f,x,y,opts.whitespace_characters[id],1,style,p);
                    } else { put(f,x,y," ",1,style,p); }
                } else {
                    put(f, x, y, text[p..next], width, style, p);
                }
            }
            col += width;
            previous = p;
            p = next;
        }
        if opts.indent_guides {
            if leading && p < row.line_end && col >= v.left+v.body.width {
                indent_level = col+indent-1;
            }
            draw_indent_guides(f,v,opts,y,indent_level,indent);
        }
        if note.height > 0 || note.eol >= 0 {
            draw_diagnostics(f,diagnostics,note,v.body,v.gutter,y,col-v.left,opts.diagnostics);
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
                else { hx::prev_grapheme(text,row.end) };
            for x in v.body.x-v.gutter..v.body.x { f.cells[line_start+x].source = row.line_start; }
            for x in v.body.x..right(v.body) {
                let cell .= f.cells[line_start+x];
                if cell.source < 0 { cell.source = if x < v.body.x+row.prefix-v.left { row.start }
                    else { trailing }; }
            }
        }
    }
}
