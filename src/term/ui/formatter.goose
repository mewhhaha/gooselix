// Port of the screen-row logic in helix-core/src/doc_formatter.rs and
// helix-view/src/view.rs. Terminal coordinates, byte gaps, logical rows and
// wrapped rows are distinct. A final newline or EOF always owns a cell.
namespace tui;
import std;
import core.chars;
import core.graphemes;
import core.line_ending;
import core.movement;
import core.position;
import core.selection;
import view.graphics;
import view.gutter;
import tui.buffer;
import tui.text;
import term.ui.inline;
import term.ui.text_decorations.diagnostics;

// Document annotations normally belong to a frame. Retain the focused
// view's positions and diagnostic messages while processing the next
// batch of keys. Inactive splits and newer revisions cannot see them.
root struct ViewAnnotations {
    id: i64 = 0,
    hint_layout: i64 = 0,
    revision: i64 = -1,
    cursor: i64 = 0,
    expanded: bool = false,
    hints: Inlay[>..] = [],
    notes: Diagnostic[>..] = [],
    labels: u8[>..] = [],
}
var annotations = ViewAnnotations {};

fn has_annotations(vp: const Viewport&, opts: const Options&) -> bool {
    vp.annotation_id > 0 && vp.annotation_id == annotations.id && opts.revision == annotations.revision
}

fn bind_annotations(f: const Frame&, vp: Viewport&, opts: const Options&, cursor: i64, expanded: bool) {
    annotations.id += 1;
    annotations.revision = opts.revision;
    annotations.cursor = cursor;
    annotations.expanded = expanded;
    if opts.revision < 0 { annotations.hints.clear(); }
    else if bytes_of(annotations.hints) != bytes_of(f.inlays) {
        annotations.hints.clear();
        annotations.hints.append(f.inlays);
        annotations.hint_layout = annotations.id;
    }
    annotations.notes.clear();
    annotations.labels.clear();
    let c = opts.diagnostics;
    if opts.revision >= 0 {
        if f.diagnostics.len > 0 && (c.cursor_line > 0 || c.other_lines > 0) &&
           vp.width >= c.min_diagnostic_width+c.prefix_len {
            annotations.notes.append(f.diagnostics);
            annotations.labels.append(f.labels);
        }
    }
    if annotations.notes.len == 0 && annotations.hints.len == 0 { vp.virtual_offset = 0; }
    vp.annotation_id = if annotations.notes.len > 0 || annotations.hints.len > 0 { annotations.id } else { 0 };
}

fn wrap_width(width: i64, opts: const Options&) -> i64 {
    if opts.wrap_at_text_width && opts.text_width > 0 { min(width,opts.text_width) } else { width }
}

fn wraps(width: i64, opts: const Options&) -> bool { opts.soft_wrap && wrap_width(width,opts) > 10 }

fn wrap_geometry(vp: const Viewport&, opts: const Options&) -> WrapGeometry {
    let width = vp.width;
    let hints = if has_annotations(vp,opts) && annotations.hints.len > 0 { annotations.hint_layout } else { 0 };
    let available = wrap_width(width,opts);
    if !opts.soft_wrap || available <= 10 { return WrapGeometry { hints: hints, .. }; }
    WrapGeometry {
        width: if available < width { -available } else { available }, tab: opts.tab_width,
        retained: min(opts.max_indent_retain,available*2/5), marker: text_width(opts.wrap_indicator),
        word: min(opts.max_wrap,available/4), hints: hints
    }
}

// The same source byte may occur in a different visual row after a
// resize, :set, or temporary switch to unwrapped display. Tracking the
// byte across those changes avoids accumulating rounding on each reflow.
fn restore_anchor(text: const u8[:], vp: Viewport&, opts: const Options&, hints: const Inlay[:]) {
    if vp.anchor.line < 0 { return; }
    let saved = vp.anchor;
    if saved.revision != opts.revision || saved.line != vp.top || saved.part != vp.wrap_offset ||
       saved.byte > text.len {
        vp.anchor = WrapAnchor {};
        return;
    }
    let geometry = wrap_geometry(vp,opts);
    if saved.geometry == geometry { return; }
    var part = 0;
    if geometry.width != 0 || has_hint_break(hints) {
        let start = hx::line_pos(text,vp.top,opts.revision);
        let end = visible_line_end(text,vp.top,start,opts.revision);
        part = seek_part(text,vp.top,start,end,vp.width,opts,hints,-1,saved.byte).part;
    }
    vp.wrap_offset = part;
    vp.anchor.part = part;
    vp.anchor.geometry = geometry;
}

fn remember_anchor(text: const u8[:], vp: Viewport&, opts: const Options&, row: VisualLine) {
    if row.line != vp.top || row.part != vp.wrap_offset { return; }
    if vp.anchor.line == vp.top && vp.anchor.part == vp.wrap_offset &&
       vp.anchor.revision == opts.revision { return; }
    if (row.part == 0 && vp.virtual_offset == 0) || row.start == row.end || opts.revision < 0 {
        vp.anchor = WrapAnchor {};
        return;
    }
    let byte = if vp.virtual_offset == 0 { row.start }
               else if last_part(row) { row.line_end } else { hx::prev_grapheme(text,row.end,true) };
    vp.anchor = WrapAnchor { revision: opts.revision, line: row.line, part: row.part,
                              byte: byte, geometry: wrap_geometry(vp,opts) };
}

fn indent_columns(text: const u8[:], start: i64, end: i64, tab_width: i64, limit: i64 = 65535) -> i64 {
    var p = start;
    var col = 0;
    while p < end && col <= limit && (text[p] == ' ' || text[p] == '\t') {
        col += hx::grapheme_width(text, p, col, tab_width);
        p += 1;
    }
    col
}

fn measure_document(text: const u8[:], c: LineCache&, cursor: i64, opts: const Options&) {
    let reuse = opts.revision >= 0 && c.revision == opts.revision && c.size == text.len;
    if !reuse {
        c = LineCache { revision: opts.revision, size: text.len, lines: hx::line_count(text,opts.revision), .. };
    }
    let same_line = reuse && cursor >= c.start && cursor <= c.end;
    let indexed = hx::lines_indexed(text.len,opts.revision);
    if !same_line {
        if indexed || !reuse { c.row = hx::line_number(text,cursor,opts.revision); }
        else if cursor >= c.cursor { c.row += hx::line_number(text[c.cursor..cursor], cursor - c.cursor); }
        else { c.row -= hx::line_number(text[cursor..c.cursor], c.cursor - cursor); }
        if indexed {
            c.start = hx::line_pos(text,c.row,opts.revision);
            let next = hx::line_pos(text,c.row+1,opts.revision);
            c.end = c.start + hx::end_without_line_ending(text[c.start..next]);
        } else {
            c.start = hx::line_start(text, cursor);
            c.end = hx::line_end(text, cursor);
        }
    }
    if !same_line || c.tab_width != opts.tab_width { c.horizontal = ColumnCheckpoint {}; }
    if indexed {
        let checkpoint = hx::column_at_byte(text,c.start,cursor,opts.tab_width,opts.revision);
        c.visual_column = checkpoint.visual;
        c.raw_column = checkpoint.raw;
        c.cursor = cursor;
        c.tab_width = opts.tab_width;
        return;
    }
    var p = c.start;
    if same_line && c.tab_width == opts.tab_width && cursor >= c.cursor {
        p = c.cursor;
    } else if c.horizontal.line == c.row && cursor >= c.horizontal.byte {
        p = c.horizontal.byte;
        c.raw_column = c.horizontal.raw_column;
        c.visual_column = c.horizontal.column;
    } else {
        c.raw_column = 0;
        c.visual_column = 0;
    }
    while p < cursor {
        let next = hx::next_grapheme(text,p,true);
        c.visual_column += hx::grapheme_width(text,p,c.visual_column,opts.tab_width,next);
        c.raw_column += 1;
        p = next;
    }
    c.cursor = cursor;
    c.tab_width = opts.tab_width;
}

fn cached_line_at(text: const u8[:], cache: LineCache&, row: i64, revision: i64) -> i64 {
    if revision < 0 || cache.size != text.len || cache.revision != revision { return hx::line_pos(text, row, revision); }
    if row == cache.first_line { return cache.first_byte; }
    if hx::lines_indexed(text.len,revision) {
        cache.first_line = row;
        cache.first_byte = hx::line_pos(text,row,revision);
        return cache.first_byte;
    }
    let near_view = row - cache.first_line;
    let near_cursor = row - cache.row;
    if abs(near_cursor) < abs(near_view) && abs(near_cursor) < 256 {
        cache.first_byte = hx::offset_lines(text, cache.start, near_cursor);
    } else if abs(near_view) < 256 {
        cache.first_byte = hx::offset_lines(text, cache.first_byte, near_view);
    } else {
        cache.first_byte = hx::line_pos(text, row, revision);
    }
    cache.first_line = row;
    cache.first_byte
}

// Port of helix-core/doc_formatter.rs's bounded checkpoint cache. A
// checkpoint starts a complete visual row, after word-boundary lookahead.
// Inline text can change independently of the document revision. Retain
// an annotated checkpoint only while its exact layout is still available.
const WRAP_INTERVAL = 1024;
const WRAP_LINES = 16;
const WRAP_POINTS = 256;
struct WrapPoint { byte: i64 = 0, part: i64 = 0, hint: i64 = -1 }
struct WrapIndex {
    revision: i64 = -1, start: i64 = 0, end: i64 = 0,
    width: i64 = 0, prefix: i64 = 0, tab: i64 = 0, word: i64 = 0,
    hint_layout: i64 = 0,
    count: i64 = 0, interval: i64 = WRAP_INTERVAL, used: i64 = 0,
}
var wrap_clock = 0;
var wrap_entries: WrapIndex[WRAP_LINES] = [WrapIndex {}; WRAP_LINES];
var wrap_points: WrapPoint[WRAP_LINES*WRAP_POINTS] = [WrapPoint {}; WRAP_LINES*WRAP_POINTS];

fn wrap_index(revision: i64, start: i64, end: i64, width: i64,
              prefix: i64, tab: i64, word: i64, layout: i64, hint: i64) -> i64 {
    wrap_clock += 1;
    var oldest = 0;
    for &entry,i in wrap_entries {
        if entry.revision == revision && entry.hint_layout == layout && entry.start == start && entry.end == end &&
           entry.width == width && entry.prefix == prefix && entry.tab == tab && entry.word == word {
            entry.used = wrap_clock;
            return i;
        }
        if entry.used < wrap_entries[oldest].used { oldest = i; }
    }
    wrap_entries[oldest] = WrapIndex { revision: revision, start: start, end: end, width: width,
        prefix: prefix, tab: tab, word: word, hint_layout: layout, count: 1, used: wrap_clock, .. };
    wrap_points[oldest*WRAP_POINTS] = WrapPoint { byte: start, hint: if layout > 0 { hint } else { -1 }, .. };
    oldest
}

fn wrap_start(index: i64, byte: i64, part: i64, radius: i64) -> WrapPoint {
    let base = index*WRAP_POINTS;
    var low = 0;
    var high = wrap_entries[index].count;
    while low < high {
        let mid = low+(high-low)/2;
        let p = wrap_points[base+mid];
        if (part >= 0 && p.part <= part) || (part < 0 && p.byte <= byte) { low = mid+1; }
        else { high = mid; }
    }
    var at = max(0,low-1);
    let cutoff = wrap_points[base+at].part-radius;
    while at > 0 && wrap_points[base+at].part > cutoff { at -= 1; }
    wrap_points[base+at]
}

fn record_wrap(index: i64, byte: i64, part: i64, hint: i64) {
    let row .= wrap_entries[index];
    let base = index*WRAP_POINTS;
    let prev = wrap_points[base+row.count-1];
    let next = if row.hint_layout > 0 { hint } else { -1 };
    if byte-prev.byte+next-prev.hint < row.interval { return; }
    if row.count == WRAP_POINTS {
        // Preserve checkpoints all the way back to column zero, increasing
        // their spacing instead of dropping the beginning of a long line.
        row.count /= 2;
        for i in row.count { wrap_points[base+i] = wrap_points[base+i*2]; }
        row.interval *= 2;
    }
    wrap_points[base+row.count] = WrapPoint { byte: byte, part: part, hint: next };
    row.count += 1;
}

// A hard line break in an annotation splits its document line even when
// soft wrapping is disabled. None of the fragments has a wrap prefix.
fn unwrapped_line(rows: VisualLine[>..]&, line: i64, start: i64, end: i64, hints: const Inlay[:]) {
    var first = start;
    var part = 0;
    var hint = first_inlay(hints,start);
    for i in hint..hints.len {
        let current = hints[i];
        if current.pos > end { break; }
        if !current.newline { continue; }
        rows.push(VisualLine {
            line: line, part: part, start: first, end: current.pos,
            line_start: start, line_end: end, prefix: 0, hint_start: hint, hint_end: i+1, ..
        });
        first = current.pos;
        hint = i+1;
        part += 1;
    }
    rows.push(VisualLine {
        line: line, part: part, start: first, end: end+1,
        line_start: start, line_end: end, prefix: 0, hint_start: hint, ..
    });
}

fn format_line(rows: VisualLine[>..]&, text: const u8[:], line: i64, start: i64,
               end: i64, width: i64, opts: const Options&, hints: const Inlay[:],
               target: i64 = -1, target_part: i64 = -1, radius: i64 = 0) {
    let available = wrap_width(width,opts);
    // Apart from tabs and inlays, a grapheme takes at most its UTF-8 byte
    // length in columns. Reserve one extra column for the line ending.
    if !opts.soft_wrap || available <= 10 ||
       (end-start < available && hints.len == 0 && find(text[start..end],"\t") < 0) {
        unwrapped_line(rows,line,start,end,hints);
        return;
    }
    let at_text_width = available < width;
    let indent = indent_columns(text,start,end,opts.tab_width,available);
    let retained = if indent <= min(opts.max_indent_retain, available * 2 / 5) { indent } else { 0 };
    let marker = min(text_width(opts.wrap_indicator),available-1-retained);
    let max_wrap = clamp(opts.max_wrap, 0, available / 4);
    let next = first_inlay(hints,start);
    let annotated = next < hints.len && hints[next].pos <= end;
    let span = if annotated && hints.len > 128 {
        end-start+first_inlay(hints,end+1)-next
    } else { end-start };
    let bounded = radius > 0 && radius <= 65536 && span > min(4096,max(128,available*radius));
    var index = -1;
    var initial = WrapPoint { byte: start, .. };
    if bounded && span > 4096 && opts.revision >= 0 {
        if !annotated || (annotations.revision == opts.revision &&
                          bytes_of(annotations.hints) == bytes_of(hints)) {
            let layout = if annotated { annotations.hint_layout } else { 0 };
            let key_width = if at_text_width { -available } else { available };
            index = wrap_index(opts.revision,start,end,key_width,marker+retained,opts.tab_width,max_wrap,layout,next);
            initial = wrap_start(index,target,target_part,radius);
        }
    }
    var preceding: VisualLine[>..] = [];
    var head = 0;
    var seeking = bounded;
    var stop = -1;
    var first = initial.byte;
    var part = initial.part;
    var hint = if initial.hint >= 0 { initial.hint } else { next };
    loop {
        if index >= 0 { record_wrap(index,first,part,hint); }
        let hard = hint > 0 && hints[hint-1].pos == first && hints[hint-1].newline;
        let prefix = if part == 0 || hard { 0 } else { marker + retained };
        let p,past = wrap_gap(text,first,end,prefix,available,at_text_width,max_wrap,opts.tab_width,hints,hint);
        let row = VisualLine {
            line: line, part: part, start: first, end: p,
            line_start: start, line_end: end, prefix: prefix,
            hint_start: hint, hint_end: past, ..
        };
        if seeking && (p > end || (target_part < 0 && p > target) ||
                       (target_part >= 0 && part >= target_part)) {
            rows.append(preceding[head..]);
            rows.append(preceding[..head]);
            seeking = false;
            stop = part+radius;
        }
        if seeking {
            if preceding.len < radius { preceding.push(row); }
            else { preceding[head] = row; head = (head+1)%radius; }
        } else { rows.push(row); }
        if p > end || part == stop { break; }
        first = p;
        hint = past;
        part += 1;
    }
}

fn column_in_row(text: const u8[:], row: VisualLine, pos: i64,
                 tab_width: i64, hints: const Inlay[:]) -> i64 {
    var i = row_hints(hints,row);
    var p = row.start;
    var col = row.prefix;
    while p < pos && p < row.line_end {
        col += inlay_width(hints,i,p,col,tab_width);
        let after = hx::next_grapheme(text,p,true);
        col += hx::grapheme_width(text, p, col, tab_width,after);
        p = after;
    }
    col + inlay_width(hints,i,p,col,tab_width)
}

// Cursor columns span the viewport even for cursors outside it. Read
// sorted selections once, sharing line bounds, row breaks and tab stops
// instead of reformatting the prefix of a long line for every cursor.
struct CursorColumns {
    line: hx::LineCursor = hx::LineCursor {},
    byte: i64 = 0,
    col: i64 = 0,
    hint: i64 = 0,
    slot: i64 = -1,
    rows: VisualLine[>..] = [],
}

fn next_cursor_column(walk: CursorColumns&, text: const u8[:], pos: i64, width: i64,
                      left: i64, opts: const Options&, hints: const Inlay[:]) -> i64 {
    let plain = !opts.soft_wrap && hints.len == 0;
    if plain {
        // A backwards scan of the gap between cursors is enough when
        // formatting does not depend on the remainder of the line.
        if walk.byte > pos { walk.byte = 0; walk.col = 0; }
        let start = hx::line_start(text[walk.byte..pos],pos-walk.byte);
        if start > 0 { walk.byte += start; walk.col = 0; }
    } else if hx::seek_line(text,walk.line,pos,opts.revision) || pos < walk.byte {
        let line = walk.line;
        walk.byte = line.start;
        walk.col = 0;
        walk.hint = first_inlay(hints,line.start);
        walk.slot = -1;
        let available = wrap_width(width,opts);
        let annotated = walk.hint < hints.len && hints[walk.hint].pos <= line.end;
        if annotated || (opts.soft_wrap && available > 10 &&
             (line.end-line.start >= available || find(text[line.start..line.end],"\t") >= 0)) {
            walk.rows.clear();
            walk.slot = 0;
        }
    }
    if walk.slot >= 0 {
        let previous = walk.slot;
        while walk.slot < walk.rows.len && walk.rows[walk.slot].end <= pos { walk.slot += 1; }
        let seek = walk.slot == walk.rows.len;
        if seek {
            // Only row-local source positions and prefixes are needed.
            // Skip the absolute line-number lookup on inactive buffers.
            walk.rows.clear();
            format_line(walk.rows,text,0,walk.line.start,walk.line.end,width,opts,hints,pos,-1,32);
            walk.slot = 0;
            while walk.slot+1 < walk.rows.len && walk.rows[walk.slot].end <= pos { walk.slot += 1; }
        }
        if seek || previous != walk.slot {
            let row = walk.rows[walk.slot];
            walk.byte = row.start;
            walk.col = row.prefix;
            walk.hint = row_hints(hints,row);
        }
    }
    // At and beyond the right edge, only a new row can bring the next
    // cursor back into the viewport. It will reset the running column.
    while walk.byte < pos && walk.col < left+width {
        if walk.hint < hints.len {
            walk.col += inlay_width(hints,walk.hint,walk.byte,walk.col,opts.tab_width);
        }
        let after = hx::next_grapheme(text,walk.byte,true);
        walk.col += hx::grapheme_width(text,walk.byte,walk.col,opts.tab_width,after);
        walk.byte = after;
    }
    if walk.hint < hints.len && walk.byte == pos {
        walk.col += inlay_width(hints,walk.hint,pos,walk.col,opts.tab_width);
    }
    if plain { walk.byte = pos; }
    walk.col
}

fn byte_in_row(text: const u8[:], row: VisualLine, column: i64, tab_width: i64) -> i64 {
    var p = row.start;
    var col = row.prefix;
    while p < row.line_end && col < column {
        let next = hx::next_grapheme(text,p,true);
        let w = hx::grapheme_width(text,p,col,tab_width,next);
        if col + w > column || next >= row.end { break; }
        p = next;
        col += w;
    }
    p
}

fn scroll_to(offset: i64, cursor: i64, span: i64, scrolloff: i64) -> i64 {
    let before = clamp(scrolloff, 0, max(0, span - 1) / 2);
    let after = clamp(scrolloff, 0, span / 2);
    if cursor < offset + before { return max(0, cursor - before); }
    if cursor + after >= offset + span { return max(0, cursor + after - span + 1); }
    max(0, offset)
}

// Keep a byte gap and both column counts at the left of long lines.
// Snap to a stable page so one-column motions can reuse syntax captures.
// The checkpoint always falls on a grapheme boundary, including when
// the horizontal scroll position cuts through a wide glyph or tab.
fn horizontal_window(row: VisualLine&, text: const u8[:], vp: Viewport&, tab_width: i64) {
    if row.line_end-row.line_start <= 4096 { return; }
    let left = vp.left / 1024 * 1024;
    var seek = vp.cache.horizontal;
    if seek.line != row.line || seek.column > left || seek.column + 1024 <= left {
        let c = hx::column_at_visual(text,row.start,left,tab_width,vp.cache.revision);
        seek = ColumnCheckpoint { line: row.line, byte: c.byte, column: c.visual,
                                  raw_column: c.raw, leading: c.leading };
    }
    while seek.byte < row.line_end && seek.column < left {
        let next = hx::next_grapheme(text,seek.byte,true);
        let w = hx::grapheme_width(text,seek.byte,seek.column,tab_width,next);
        if seek.column + w > left { break; }
        if text[seek.byte] != ' ' && text[seek.byte] != '\t' { seek.leading = false; }
        seek.byte = next;
        seek.raw_column += 1;
        seek.column += w;
    }
    if row.line == vp.cache.row { vp.cache.horizontal = seek; }
    row.start = seek.byte;
    row.prefix = seek.column;
    row.leading = seek.leading;
    let budget = 2048 + vp.width;
    if row.line_end-row.start > budget {
        let past = hx::offset_graphemes(text,row.start,budget);
        if past < row.line_end { row.end = past; }
    }
}

fn visible_line_end(text: const u8[:], row: i64, pos: i64, revision: i64) -> i64 {
    let probe = min(text.len,pos+1024);
    let at = hx::line_end(text[..probe],pos);
    if at < probe || at == text.len { return at; }
    if !hx::lines_indexed(text.len,revision) { return hx::line_end(text,at); }
    let next = hx::line_pos(text,row+1,revision);
    pos+hx::end_without_line_ending(text[pos..next])
}

// Between keystrokes the viewport must follow the cursor even if another
// key arrives before the next redraw. Walk backward only as far as the
// scrolloff window, without formatting the rows below the cursor.
fn follow_wrapped(text: const u8[:], vp: Viewport&, opts: const Options&,
                  cursor: i64, current: i64, hints: const Inlay[:] = []) {
    var rows: VisualLine[>..] = [];
    let first = wrapped_anchor(rows,text,vp,opts,cursor,current,hints,1);
    if first < rows.len { remember_anchor(text,vp,opts,rows[first]); }
}

// Retain the top line's breaks for the drawing pass. When the current
// paragraph covers the entire viewport, this is the only one formatted.
fn wrapped_anchor(rows: VisualLine[>..]&, text: const u8[:], vp: Viewport&, opts: const Options&,
                  cursor: i64, current: i64, hints: const Inlay[:], radius: i64) -> i64 {
    let height = max(1,vp.height);
    let before = clamp(opts.scrolloff,0,(height-1)/2);
    let far = height-1-clamp(opts.scrolloff,0,height/2);
    let top = max(0,vp.top);
    let indexed = hx::lines_indexed(text.len,opts.revision);
    var line = current;
    var start = if indexed { hx::line_pos(text,line,opts.revision) } else { hx::line_start(text,cursor) };
    var end = visible_line_end(text,line,start,opts.revision);
    var point = cursor;
    var crossed = 0;
    var target = if top > line { before } else { far };
    loop {
        rows.clear();
        format_line(rows,text,line,start,end,vp.width,opts,hints,point,-1,radius);
        var part = rows[rows.len-1].part;
        if point < end {
            for row in rows { if in_row(row,point) { part = row.part; break; } }
        }
        if line == top {
            let distance = crossed+part-clamp(vp.wrap_offset,0,part);
            target = clamp(distance,before,far);
        }
        if crossed+part >= target || line == 0 {
            vp.top = line;
            vp.wrap_offset = max(0,crossed+part-target);
            vp.left = 0;
            return max(0,vp.wrap_offset-rows[0].part);
        }
        crossed += part+1;
        line -= 1;
        end = hx::prev_grapheme(text,start,true);
        start = if indexed { hx::line_pos(text,line,opts.revision) } else { hx::line_start(text,end) };
        point = end;
    }
}

// Return the index of the first row to draw. Stop once a screenful of
// visual rows has been collected. In particular, a very long paragraph
// does not force any layout of the following off-screen paragraphs.
fn visible_rows(rows: VisualLine[>..]&, text: const u8[:], vp: Viewport&, opts: const Options&,
                cursor: i64, current: i64, lines: i64, hints: const Inlay[:],
                resized: bool = false) -> i64 {
    restore_anchor(text,vp,opts,hints);
    let wrapped = wraps(vp.width, opts);
    let fragmented = wrapped || has_hint_break(hints);
    let follow = (opts.follow_cursor || resized) && !follow_annotations(text,vp,opts,cursor,current);
    let extra = if hints.len == 0 { 0 } else { vp.virtual_offset };
    let height = max(1,vp.height)+extra;
    vp.top = clamp(vp.top, 0, lines - 1);
    if !fragmented {
        vp.wrap_offset = 0;
        if follow {
            vp.top = scroll_to(vp.top, current, height, opts.scrolloff);
            var col = vp.cache.visual_column;
            let h = first_inlay(hints,vp.cache.start);
            if (h < hints.len && hints[h].pos <= cursor) || vp.cache.size != text.len ||
               vp.cache.cursor != cursor || vp.cache.revision != opts.revision {
                let row = VisualLine {
                    line: current, part: 0, start: hx::line_start(text, cursor),
                    end: cursor + 1, line_start: 0, line_end: cursor, prefix: 0, ..
                };
                col = column_in_row(text, row, cursor, opts.tab_width, hints);
            }
            vp.left = scroll_to(vp.left, col, max(1, vp.width), opts.scrolloff);
            let w = hx::grapheme_width(text, cursor, col, opts.tab_width);
            if w <= vp.width { vp.left = max(vp.left, col + w - vp.width); }
        }
    } else if wrapped { vp.left = 0; }

    var anchor = 0;
    var first = vp.top;
    var pos = 0;
    if fragmented && follow {
        anchor = wrapped_anchor(rows,text,vp,opts,cursor,current,hints,height);
        remember_anchor(text,vp,opts,rows[anchor]);
        if rows.len-anchor >= height { return anchor; }
        first = vp.top+1;
        pos = hx::next_grapheme(text,rows[anchor].line_end,true);
    } else { pos = cached_line_at(text,vp.cache,first,opts.revision); }
    let past = min(lines,vp.top+height);
    for line in first..past {
        let end = if line == current && vp.cache.size == text.len &&
            vp.cache.start == pos && vp.cache.revision == opts.revision {
            vp.cache.end
        } else { visible_line_end(text,line,pos,opts.revision) };
        let before = rows.len;
        let part = if line == vp.top { vp.wrap_offset } else { -1 };
        format_line(rows,text,line,pos,end,vp.width,opts,hints,pos,part,height);
        if !wrapped && end-pos > 4096 {
            let h = first_inlay(hints,pos);
            if h >= hints.len || hints[h].pos > end { horizontal_window(rows[before],text,vp,opts.tab_width); }
        }
        if fragmented && line == vp.top {
            anchor = before+clamp(vp.wrap_offset-rows[before].part,0,rows.len-before-1);
            // At the start of the buffer the viewport has no preceding
            // source byte to anchor on. Resolve byte zero to the first
            // row holding a document grapheme, as render_text does.
            while line == 0 && anchor+1 < rows.len && rows[anchor].end == 0 { anchor += 1; }
            vp.wrap_offset = rows[anchor].part;
        }
        if rows.len-anchor >= height { break; }
        pos = hx::next_grapheme(text,end,true);
    }
    if anchor < rows.len { remember_anchor(text,vp,opts,rows[anchor]); }
    anchor
}

// move_vertically carries both coordinates within the logical line. A
// short line clamps the cursor to its end without forgetting the desired
// wrap row for the next gj or gk. Line annotations never move the cursor.
fn move_logical(text: const u8[:], r: hx::Range, delta: i64, extend: bool,
                vp: Viewport, opts: const Options&, hints: const Inlay[:] = []) -> hx::Range {
    if has_annotations(vp,opts) && hints.len == 0 {
        return logical_row(text,r,delta,extend,vp,opts,annotations.hints);
    }
    logical_row(text,r,delta,extend,vp,opts,hints)
}

fn logical_row(text: const u8[:], r: hx::Range, delta: i64, extend: bool,
               vp: Viewport, opts: const Options&, hints: const Inlay[:]) -> hx::Range {
    let distance = clamp(delta,-text.len-1,text.len+1);
    if !wraps(vp.width,opts) && hints.len == 0 && r.old_row == 0 {
        return hx::move_vertically(text,r,distance,extend,opts.tab_width,opts.revision);
    }
    let cursor = hx::cursor(text,r);
    let current = hx::line_number(text,cursor,opts.revision);
    let start = hx::line_pos(text,current,opts.revision);
    let end = visible_line_end(text,current,start,opts.revision);
    let source = seek_part(text,current,start,end,vp.width,opts,hints,-1,cursor);
    let part = max(source.part,r.old_row);
    let col = if r.old_col >= 0 { r.old_col } else { column_in_row(text,source,cursor,opts.tab_width,hints) };
    let line = clamp(current+distance,0,hx::line_count(text,opts.revision)-1);
    let first = hx::line_pos(text,line,opts.revision);
    if extend && first == text.len { return r; }
    let past = visible_line_end(text,line,first,opts.revision);
    let target = seek_part(text,line,first,past,vp.width,opts,hints,part,first);
    // Unlike forward visual motion, logical motion keeps the previous
    // real grapheme if the requested wrap row consists entirely of inlays.
    let at = if target.part < part { past }
             else if target.start == target.end && target.start > target.line_start {
                 hx::prev_grapheme(text,target.start,true)
             } else { row_position(text,target,col,opts.tab_width,hints) };
    var result = hx::put_cursor(text,r,at,extend);
    result.old_row = part;
    result.old_col = col;
    result
}

// Visual motion preserves the requested screen column across shorter rows.
fn move_visual(text: const u8[:], r: hx::Range, delta: i64, extend: bool,
               vp: Viewport, opts: const Options&, hints: const Inlay[:] = []) -> hx::Range {
    // helix-core's visual-line motion retains inline text, but skips
    // diagnostic-only lines. A scroll operation includes both kinds.
    var plain = vp;
    plain.annotation_id = 0;
    plain.virtual_offset = 0;
    if has_annotations(vp,opts) && hints.len == 0 {
        return move_source_row(text,r,delta,extend,plain,opts,annotations.hints);
    }
    move_source_row(text,r,delta,extend,plain,opts,hints)
}

fn move_source_row(text: const u8[:], r: hx::Range, delta: i64, extend: bool,
                   vp: Viewport, opts: const Options&, hints: const Inlay[:]) -> hx::Range {
    let distance = clamp(delta,-text.len-1,text.len+1);
    if !wraps(vp.width,opts) {
        return logical_row(text,r,distance,extend,vp,opts,hints);
    }
    let cursor = hx::cursor(text,r);
    let line = hx::line_number(text,cursor,opts.revision);
    let start = hx::line_pos(text,line,opts.revision);
    let end = visible_line_end(text,line,start,opts.revision);
    // visual_offset_from_block supplies the cursor row, then
    // char_idx_at_visual_offset moves relative to the row containing
    // the block anchor. Long hints can push that anchor below row zero.
    let leading = first_source_part(text,line,start,end,vp.width,opts,hints);
    let offset = distance+leading;
    // Keep a small window for local j/k motions. Large counts seek by
    // wrap checkpoint rather than allocating a row per skipped position.
    var rows: VisualLine[>..] = [];
    let radius = clamp(abs(offset),1,64);
    format_line(rows,text,line,start,end,vp.width,opts,hints,cursor,-1,radius);
    var at = 0;
    while at+1 < rows.len && !in_row(rows[at],cursor) { at += 1; }
    let col = if r.old_col >= 0 { r.old_col }
        else { column_in_row(text,rows[at],cursor,opts.tab_width,hints) };
    var pos = 0;
    if at+offset >= 0 && at+offset < rows.len {
        let target = rows[at+offset];
        if target.start == target.end && distance < 0 && target.start > target.line_start {
            pos = hx::prev_grapheme(text,target.start,true);
        } else { pos = row_position(text,target,col,opts.tab_width,hints); }
    } else {
        var anchor = vp;
        anchor.top = line;
        anchor.wrap_offset = rows[at].part;
        pos = viewport_line(text,anchor,opts,offset,col,hints,distance > 0);
    }
    if extend && pos == text.len && (text.len == 0 || text[text.len-1] == '\n') { return r; }
    var result = hx::put_cursor(text,r,pos,extend);
    result.old_row = 0;
    result.old_col = col;
    result
}

// View alignment and coordinate conversions from helix-view/src/view.rs.
// The horizontal offset is measured in cells. A wrapped vertical offset
// counts display rows within the top logical line.
fn measure_viewport(text: const u8[:], vp: Viewport&, opts: const Options&, pane: Rect) {
    let count = hx::line_count(text,opts.revision);
    let empty = text.len == 0 || text[text.len-1] == '\n';
    vp.gutter = gutter_width(count,empty,pane.width,opts);
    vp.width = max(0,pane.width-vp.gutter);
    vp.height = max(0,pane.height-1);
    if has_annotations(vp,opts) { restore_anchor(text,vp,opts,annotations.hints); }
    else { restore_anchor(text,vp,opts,[]); }
}

struct VisualOffset {
    line: i64, part: i64, byte: i64, moved: i64,
    virtual_offset: i64 = 0,
}

// A row made entirely of inline text maps to the preceding source
// grapheme and the number of virtual rows after it. Before the first
// grapheme in a formatter block previous_document_position is (start,0).
fn row_offset(text: const u8[:], row: VisualLine, moved: i64, origin: i64,
              width: i64, opts: const Options&, hints: const Inlay[:]) -> VisualOffset {
    var result = VisualOffset { line: row.line, part: row.part, byte: row.start, moved: moved, .. };
    if row.start < row.end { return result; }
    if row.start == row.line_start && row.line == origin {
        result.part = first_source_part(text,row.line,row.line_start,row.line_end,width,opts,hints);
        result.virtual_offset = row.part;
        return result;
    }
    result.byte = hx::prev_grapheme(text,row.start,true);
    if row.start == row.line_start && row.line > 0 {
        result.line -= 1;
        let start = hx::position_line_start(text,result.byte,opts.revision);
        result.part = seek_part(text,result.line,start,result.byte,width,opts,hints,-1,result.byte).part;
        result.virtual_offset = row.part+1;
    } else {
        result.part = seek_part(text,row.line,row.line_start,row.line_end,width,opts,hints,-1,result.byte).part;
        result.virtual_offset = max(0,row.part-result.part);
    }
    result
}

// A seek retains just the requested row and neighboring breaks on very
// long lines. The formatter will restart from the nearest wrap checkpoint.
fn seek_part(text: const u8[:], line: i64, start: i64, end: i64, width: i64,
             opts: const Options&, hints: const Inlay[:], part: i64, byte: i64) -> VisualLine {
    var rows: VisualLine[>..] = [];
    format_line(rows,text,line,start,end,width,opts,hints,byte,part,1);
    selected_row(rows,part,byte)
}

fn selected_row(rows: const VisualLine[:], part: i64, byte: i64) -> VisualLine {
    if part >= 0 { return rows[clamp(part-rows[0].part,0,rows.len-1)]; }
    for row in rows { if in_row(row,byte) { return row; } }
    rows[rows.len-1]
}

fn first_source_part(text: const u8[:], line: i64, start: i64, end: i64, width: i64,
                     opts: const Options&, hints: const Inlay[:]) -> i64 {
    let first = first_inlay(hints,start);
    if first >= hints.len || hints[first].pos != start { return 0; }
    seek_part(text,line,start,end,width,opts,hints,-1,start).part
}

fn annotation_height(text: const u8[:], row: VisualLine, vp: Viewport, opts: const Options&) -> i64 {
    var i = first_diagnostic(annotations.notes,row.start);
    if i == annotations.notes.len || annotations.notes[i].start >= row.end { return 0; }
    var layout = DiagnosticLayout {};
    let line,_ = measure_diagnostic_row(layout,annotations.notes,annotations.labels,
        annotations.hints,i,text,row,vp.width,vp.left,in_row(row,annotations.cursor),
        opts,annotations.expanded,true);
    line.height
}

// An offset walk checks each neighboring visual row for diagnostic lines.
// Keep one small formatter window for this walk so a single long source
// line needs one checkpoint seek instead of one seek per screen row.
fn nearby_row(rows: VisualLine[>..]&, text: const u8[:], vp: const Viewport&, opts: const Options&,
              line: i64, start: i64, end: i64, part: i64, byte: i64) -> VisualLine {
    if part >= 0 && rows.len > 0 && rows[0].line == line &&
       part >= rows[0].part && part <= rows[rows.len-1].part {
        return rows[part-rows[0].part];
    }
    rows.clear();
    format_line(rows,text,line,start,end,vp.width,opts,annotations.hints,byte,part,clamp(vp.height,8,64));
    selected_row(rows,part,byte)
}

fn adjacent_row(rows: VisualLine[>..]&, text: const u8[:], row: VisualLine,
                vp: const Viewport&, opts: const Options&, forward: bool) -> VisualLine {
    if (forward && !last_part(row)) || (!forward && row.part > 0) {
        let part = if forward { row.part+1 } else { row.part-1 };
        return nearby_row(rows,text,vp,opts,row.line,row.line_start,row.line_end,part,row.start);
    }
    if forward {
        let start = hx::next_grapheme(text,row.line_end,true);
        let end = visible_line_end(text,row.line+1,start,opts.revision);
        return nearby_row(rows,text,vp,opts,row.line+1,start,end,0,start);
    }
    let end = hx::prev_grapheme(text,row.line_start,true);
    let start = hx::position_line_start(text,end,opts.revision);
    nearby_row(rows,text,vp,opts,row.line-1,start,end,-1,end)
}

// Keep the anchor as a real source row plus an offset into its following
// virtual lines. This represents scrolling partway through a diagnostic,
// which cannot be expressed as a line number or wrap offset alone.
fn follow_annotations(text: const u8[:], vp: Viewport&, opts: const Options&,
                      cursor: i64, current: i64) -> bool {
    if !has_annotations(vp,opts) { return false; }
    let start = hx::line_pos(text,current,opts.revision);
    let end = visible_line_end(text,current,start,opts.revision);
    if annotations.cursor < start || annotations.cursor > end { annotations.expanded = false; }
    annotations.cursor = cursor;
    var window: VisualLine[>..] = [];
    var row = nearby_row(window,text,vp,opts,current,start,end,-1,cursor);
    if !wraps(vp.width,opts) {
        let col = if annotations.hints.len == 0 { hx::visual_col(text,cursor,opts.tab_width,opts.revision) }
                  else { column_in_row(text,row,cursor,opts.tab_width,annotations.hints) };
        vp.left = scroll_to(vp.left,col,max(1,vp.width),opts.scrolloff);
        let width = hx::grapheme_width(text,cursor,col,opts.tab_width);
        if width <= vp.width { vp.left = max(vp.left,col+width-vp.width); }
    } else { vp.left = 0; }
    let height = max(1,vp.height);
    let before = clamp(opts.scrolloff,0,(height-1)/2);
    let far = height-1-clamp(opts.scrolloff,0,height/2);
    var distance = 0;
    let cursor_part = row.part;
    var leading_hints = false;
    var target = if current < vp.top || (current == vp.top && row.part < vp.wrap_offset) { before } else { far };
    loop {
        if row.line == vp.top && row.part == vp.wrap_offset {
            target = clamp(distance-vp.virtual_offset,before,far);
        }
        if distance >= target || (row.line == 0 && row.part == 0) {
            if (leading_hints || row.start == row.end) &&
               (row.line != vp.top || row.part != vp.wrap_offset) {
                var anchor = vp;
                anchor.top = current;
                anchor.wrap_offset = cursor_part;
                anchor.virtual_offset = 0;
                let result = visual_offset(text,anchor,opts,-target);
                vp.top = result.line;
                vp.wrap_offset = result.part;
                vp.virtual_offset = result.virtual_offset;
                return true;
            }
            vp.top = row.line;
            vp.wrap_offset = row.part;
            vp.virtual_offset = max(0,distance-target);
            return true;
        }
        if row.part == 0 && row.start == row.end { leading_hints = true; }
        row = adjacent_row(window,text,row,vp,opts,false);
        distance += 1+annotation_height(text,row,vp,opts);
    }
}

fn annotation_offset(text: const u8[:], vp: Viewport, opts: const Options&, offset: i64) -> VisualOffset {
    let top = clamp(vp.top,0,hx::line_count(text,opts.revision)-1);
    let start = hx::line_pos(text,top,opts.revision);
    let end = visible_line_end(text,top,start,opts.revision);
    var window: VisualLine[>..] = [];
    var row = nearby_row(window,text,vp,opts,top,start,end,vp.wrap_offset,start);
    var remain = offset+vp.virtual_offset;
    while remain < 0 && (row.line > 0 || row.part > 0) {
        // Moving to the previous block counts the leading virtual rows
        // between this block's start and its first document grapheme.
        if row.part == 0 && row.start == row.end {
            remain += first_source_part(text,row.line,row.line_start,row.line_end,
                                        vp.width,opts,annotations.hints);
        }
        row = adjacent_row(window,text,row,vp,opts,false);
        remain += 1+annotation_height(text,row,vp,opts);
    }
    let origin = row.line;
    while remain > 0 && !(last_part(row) && row.line_end >= text.len) {
        let n = annotation_height(text,row,vp,opts);
        if remain <= n {
            let byte = if last_part(row) { row.line_end } else { hx::prev_grapheme(text,row.end,true) };
            return VisualOffset { line: row.line, part: row.part, byte: byte,
                                  moved: offset, virtual_offset: remain, .. };
        }
        remain -= 1+n;
        row = adjacent_row(window,text,row,vp,opts,true);
    }
    var result = row_offset(text,row,offset-remain,origin,vp.width,opts,annotations.hints);
    if result.line < row.line || result.part < row.part {
        // A virtual row of inlays anchored on the previous grapheme also
        // follows any diagnostics attached to that grapheme's source row.
        let line_start = if result.line == row.line { row.line_start }
                         else { hx::position_line_start(text,result.byte,opts.revision) };
        let line_end = if result.line == row.line { row.line_end } else { result.byte };
        let previous = seek_part(text,result.line,line_start,line_end,vp.width,opts,
                                 annotations.hints,result.part,result.byte);
        result.virtual_offset += annotation_height(text,previous,vp,opts);
    }
    result
}

fn visual_offset(text: const u8[:], vp: Viewport, opts: const Options&, offset: i64,
                 hints: const Inlay[:] = []) -> VisualOffset {
    if has_annotations(vp,opts) {
        if annotations.notes.len > 0 { return annotation_offset(text,vp,opts,offset); }
        if hints.len == 0 { return source_offset(text,vp,opts,offset,annotations.hints); }
    }
    source_offset(text,vp,opts,offset,hints)
}

fn source_offset(text: const u8[:], vp: Viewport, opts: const Options&, offset: i64,
                 hints: const Inlay[:]) -> VisualOffset {
    let lines = hx::line_count(text,opts.revision);
    let top = clamp(vp.top,0,lines-1);
    let distance = clamp(offset,-text.len-1,text.len+1);
    if !wraps(vp.width,opts) && !has_hint_break(hints) {
        let target = clamp(top+distance,0,lines-1);
        return VisualOffset { line: target, part: 0,
                   byte: hx::line_pos(text,target,opts.revision), moved: target-top, .. };
    }
    var line = top;
    var start = hx::line_pos(text,line,opts.revision);
    var end = visible_line_end(text,line,start,opts.revision);
    var part = max(0,vp.wrap_offset);
    if part > 0 {
        // A resize or edit can remove wrapped rows from the anchor line.
        part = seek_part(text,line,start,end,vp.width,opts,hints,part,start).part;
    }
    var remain = distance+vp.virtual_offset;
    while remain < 0 && part+remain < 0 && line > 0 {
        // The previous block measures up to the first real grapheme in
        // this block, including any leading lines of virtual text.
        remain += part+1+first_source_part(text,line,start,end,vp.width,opts,hints);
        line -= 1;
        end = hx::prev_grapheme(text,start,true);
        start = hx::position_line_start(text,end,opts.revision);
        part = seek_part(text,line,start,end,vp.width,opts,hints,-1,end).part;
    }
    let origin = line;
    loop {
        let target = max(0,part+remain);
        let row = seek_part(text,line,start,end,vp.width,opts,hints,target,start);
        let moved = distance-remain+row.part-part;
        if row.part >= target || line+1 >= lines {
            return row_offset(text,row,moved,origin,vp.width,opts,hints);
        }
        // The requested offset lies beyond the current physical line.
        remain -= row.part-part+1;
        line += 1;
        start = hx::next_grapheme(text,end,true);
        end = visible_line_end(text,line,start,opts.revision);
        part = 0;
    }
}

fn viewport_line(text: const u8[:], vp: Viewport, opts: const Options&, offset: i64,
                 column: i64 = -1, hints: const Inlay[:] = [], forward: bool = false) -> i64 {
    // goto_window supplies a view-relative row including vertical_offset
    // to pos_at_visual_coords. Mouse hits already use screen coordinates.
    let distance = if column < 0 && has_annotations(vp,opts) { offset+vp.virtual_offset } else { offset };
    let target = visual_offset(text,vp,opts,distance,hints);
    // A coordinate below the final display row denotes the EOF gap,
    // even if the last line has no newline. Scrolling still anchors the
    // viewport at the beginning of that last display row.
    if distance > target.moved { return text.len; }
    if target.virtual_offset > 0 {
        return if forward { hx::next_grapheme(text,target.byte,true) } else { target.byte };
    }
    let wrapped = wraps(vp.width,opts);
    let col = if column >= 0 { column } else if wrapped { 0 } else { vp.left };
    if col <= 0 { return target.byte; }
    if !wrapped && hints.len == 0 && (!has_annotations(vp,opts) || annotations.hints.len == 0) {
        return hx::pos_at_visual_col(text,target.byte,col,opts.tab_width,opts.revision);
    }
    let start = hx::line_pos(text,target.line,opts.revision);
    let end = visible_line_end(text,target.line,start,opts.revision);
    if has_annotations(vp,opts) && hints.len == 0 {
        let row = seek_part(text,target.line,start,end,vp.width,opts,annotations.hints,target.part,start);
        return row_position(text,row,col,opts.tab_width,annotations.hints);
    }
    let row = seek_part(text,target.line,start,end,vp.width,opts,hints,target.part,start);
    row_position(text,row,col,opts.tab_width,hints)
}

fn row_position(text: const u8[:], row: VisualLine, col: i64, tab_width: i64,
                hints: const Inlay[:]) -> i64 {
    if hints.len == 0 { return byte_in_row(text,row,col,tab_width); }
    var index = row_hints(hints,row);
    var at = row.start;
    var previous = at;
    var x = row.prefix;
    while at <= row.line_end && x <= col {
        x += inlay_width(hints,index,at,x,tab_width);
        if x > col { return previous; }
        if at == row.line_end { return at; }
        let next = hx::next_grapheme(text,at,true);
        x += hx::grapheme_width(text,at,x,tab_width,next);
        if x > col || next >= row.end { break; }
        previous = at;
        at = next;
    }
    at
}

fn scroll_rows(text: const u8[:], vp: Viewport&, opts: const Options&, offset: i64,
               hints: const Inlay[:] = []) {
    let current = vp;
    let target = visual_offset(text,current,opts,offset,hints);
    vp.top = target.line;
    vp.wrap_offset = target.part;
    vp.virtual_offset = target.virtual_offset;
    vp.anchor = WrapAnchor {};
    if (target.part > 0 || target.virtual_offset > 0) && opts.revision >= 0 {
        vp.anchor = WrapAnchor { revision: opts.revision, line: target.line, part: target.part,
                                  byte: target.byte, geometry: wrap_geometry(vp,opts) };
    }
    if wraps(vp.width,opts) { vp.left = 0; }
}

// Forward scrolling skips the newline before an all-virtual row.
fn scroll_boundary(text: const u8[:], vp: Viewport, opts: const Options&,
                   row: i64, forward: bool) -> i64 {
    let target = visual_offset(text,vp,opts,row);
    if row > target.moved { return text.len; }
    if forward && target.virtual_offset > 0 {
        return hx::next_grapheme(text,target.byte,true);
    }
    target.byte
}

fn last_visual_line(text: const u8[:], vp: Viewport, opts: const Options&,
                    hints: const Inlay[:] = []) -> i64 {
    let last = max(0,vp.height-1);
    let lines = hx::line_count(text,opts.revision);
    if vp.virtual_offset > 0 && has_annotations(vp,opts) {
        if lines-vp.top > vp.height { return last+vp.virtual_offset; }
        let edge = visual_offset(text,vp,opts,last,hints);
        if edge.line < lines-1 { return last+vp.virtual_offset; }
        return edge.moved;
    }
    if lines-clamp(vp.top,0,lines-1) > last { return last; }
    visual_offset(text,vp,opts,last,hints).moved
}

fn align_view(text: const u8[:], vp: Viewport&, opts: const Options&, cursor: i64,
              relative: i64, hints: const Inlay[:] = []) {
    let at = clamp(cursor,0,text.len);
    vp.top = hx::line_number(text,at,opts.revision);
    vp.wrap_offset = 0;
    vp.virtual_offset = 0;
    if wraps(vp.width,opts) || has_hint_break(hints) ||
       (has_annotations(vp,opts) && has_hint_break(annotations.hints)) {
        let start = hx::line_pos(text,vp.top,opts.revision);
        let end = visible_line_end(text,vp.top,start,opts.revision);
        if has_annotations(vp,opts) && hints.len == 0 {
            vp.wrap_offset = seek_part(text,vp.top,start,end,vp.width,opts,annotations.hints,-1,at).part;
        } else { vp.wrap_offset = seek_part(text,vp.top,start,end,vp.width,opts,hints,-1,at).part; }
    }
    scroll_rows(text,vp,opts,-max(0,relative),hints);
}
