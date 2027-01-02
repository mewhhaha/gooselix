// helix-term/src/commands.rs -- movements and selection transformations.
namespace editor;
import std;
import core.chars;
import core.comment;
import core.graphemes;
import core.position;
import core.line_ending;
import core.movement;
import core.selection;
import core.search;
import core.history;
import view.editor;
import view.document;
import view.graphics;
import term.ui.formatter;

fn last_row(e: const Editor&) -> i64 {
    hx::line_number(hx::live, max(0, hx::live.size-1), e.docs[e.doc].revision)
}

fn goto_position(e: Editor&, pos: i64, extend: bool) {
    push_jump(e);
    let text = text_through(e, max(pos, hx::hi(e.ranges[e.ranges.len-1])));
    // Last-modification offsets can fall inside an updated grapheme.
    let aligned = hx::is_grapheme_boundary(text, pos);
    for &r in e.ranges { r = hx::put_cursor(text, r, pos, extend, aligned); }
    normalize(e);
}

fn goto_line(e: Editor&, row: i64, extend: bool) {
    let pos = hx::line_pos(hx::live, clamp(row, 0, last_row(e)), e.docs[e.doc].revision);
    goto_position(e, pos, extend);
}

fn word_kind(words: keys::Words) -> hx::Words {
    match words { Word => hx::Words.Word, Long => hx::Words.Long, Sub => hx::Words.Sub }
}

fn move_motion(e: Editor&, motion: keys::Motion) {
    let n = count(e);
    let extend = e.mode == Mode.Select;
    match motion {
        Char m => {
            move_near(e) { text => hx::move_ranges_horizontally(text, e.ranges, if m.forward { n } else { -n }, m.extend); };
        },
        Line m => { move_lines(e, if m.forward { n } else { -n }, m.extend, false); },
        VisualLine m => { move_lines(e, if m.forward { n } else { -n }, m.extend, true); },
        Word m => {
            move_near(e) { text => hx::move_words(text, e.ranges, n, m.forward, m.end, word_kind(m.words), m.extend); };
        },
        Paragraph m => {
            hx::move_paragraphs(active_text(e), e.ranges, if m.forward { n } else { -n }, extend, e.docs[e.doc].revision);
        },
        LineNumber => { if e.count > 0 { goto_line(e, n-1, false); } },
        FileStart m => { goto_line(e, n-1, m.extend); },
        LastLine m => {
            goto_position(e, hx::line_pos(hx::live, last_row(e), e.docs[e.doc].revision), m.extend);
        },
        FileEnd m => { goto_position(e, hx::live.size, m.extend); },
        LastModification => {
            let pos = hx::last_edit_pos(e.history, e.docs[e.doc].branch, active_text(e));
            if pos >= 0 { goto_position(e, pos, extend); }
        },
        LineStart m => { move_in_line(e, m.extend || extend) { _, line => line.start }; },
        LineEnd m => {
            move_in_line(e, m.extend || extend) { text, line => max(line.start, hx::prev_grapheme(text, line.end)) };
        },
        LineBreak m => { move_in_line(e, m.extend || extend) { _, line => line.end }; },
        // RopeSliceExt::first_non_whitespace_char uses Rust's Unicode
        // whitespace property, including vertical space.
        FirstNonwhitespace m => {
            move_in_line(e, m.extend || extend) { text, line =>
                let pos = hx::skip_space(text, line.start, line.end);
                if pos < line.end { pos } else { -1 }
            };
        },
        Column m => {
            push_jump(e);
            move_in_line(e, m.extend) { text, line => hx::offset_graphemes(text[..line.end], line.start, n-1) };
        },
        WindowTop => { move_to_row(e) { off, _ => off+n-1 }; },
        WindowCenter => { move_to_row(e) { _, last => last/2 }; },
        WindowBottom => { move_to_row(e) { off, last => last-off-n+1 }; },
    }
    normalize(e);
}

fn move_lines(e: Editor&, delta: i64, extend: bool, visual: bool) {
    var opts = display_options(e.config, e.docs[e.doc]);
    let node .= e.tree.nodes[e.tree.focus];
    let text = near_text(e, abs(delta));
    note_unseen(opts, text);
    if node.vp.height == 0 || (e.headless && opts.soft_wrap) {
        tui::measure_viewport(text, node.vp, opts, node.area);
    }
    let vp = node.vp;
    for &r in e.ranges {
        r = if visual { tui::move_visual(text, r, delta, extend, vp, opts) }
            else { tui::move_logical(text, r, delta, extend, vp, opts) };
    }
}

// The block finds the target in a cursor's line. A cursor stays if there
// is none.
fn move_in_line<F>(e: Editor&, extend: bool) {
    let text = near_text(e);
    var line = hx::LineCursor {};
    var pos = 0;
    for &r in e.ranges {
        let at = hx::cursor(text, r, true);
        if hx::seek_line(text, line, at, e.docs[e.doc].revision) { pos = F(text, line); }
        if pos >= 0 { r = hx::put_cursor(text, r, pos, extend, true); }
    }
}

// The block picks a row of the view from the margin that the cursor keeps
// and the last row.
fn move_to_row<F>(e: Editor&) {
    var opts = display_options(e.config, e.docs[e.doc]);
    let node .= e.tree.nodes[e.tree.focus];
    let text = near_text(e);
    note_unseen(opts, text);
    tui::measure_viewport(text, node.vp, opts, node.area);
    let vp = node.vp;
    let off = min(opts.scrolloff, max(0, (vp.height-1)/2));
    let last = tui::last_visual_line(text, vp, opts);
    let row = min(max(F(off, last), off), max(0, last-off));
    let pos = tui::viewport_line(text, vp, opts, row);
    for &r in e.ranges { r = hx::put_cursor(text, r, pos, e.mode == Mode.Select, true); }
}

fn find_motion(e: Editor&, forward: bool, till: bool, extend: bool, ch: i64, n: i64) {
    hx::find_chars(active_text(e), e.ranges, ch, if forward { n } else { -n }, !till, extend, e.docs[e.doc].revision);
    normalize(e);
}

// helix-view/src/view.rs, View::ensure_cursor_in_view. A batch of
// terminal keys, a macro or a headless edit can scroll and then use gt,
// gc or gb before a screen is drawn. Keep the viewport current on input.
fn ensure_cursor(e: Editor&) {
    if !e.follow || e.quit || e.doc < 0 || e.tree.focus == 0 { return; }
    let node .= e.tree.nodes[e.tree.focus];
    var opts = display_options(e.config, e.docs[e.doc]);
    let at = cursor(e);
    let text = text_through(e, at);
    note_unseen(opts, text);
    follow_cursor(text, node.vp, opts, node.area, at);
}

fn follow_cursor(text: const u8[:], vp: tui::Viewport&, opts: const tui::Options&, area: tui::Rect, at: i64) {
    tui::measure_viewport(text, vp, opts, area);
    let row = hx::line_number(text, at, opts.revision);
    if tui::follow_annotations(text, vp, opts, at, row) { return; }
    if tui::wraps(vp.width, opts) {
        tui::follow_wrapped(text, vp, opts, at, row);
    } else {
        vp.wrap_offset = 0;
        vp.top = tui::scroll_to(vp.top, row, max(1, vp.height), opts.scrolloff);
        let col = hx::visual_col(text, at, opts.tab_width, opts.revision);
        vp.left = tui::scroll_to(vp.left, col, max(1, vp.width), opts.scrolloff);
    }
}

// Editor::_refresh. A split or a closed view resizes the other panes. They
// follow their own cursors at once, before another key moves the borders.
fn refresh_panes(e: Editor&) {
    for &node, id in e.tree.nodes {
        if id == e.tree.focus || !tui::is_view(e.tree, id) || node.vp.refresh != tui::ViewRefresh.Ensure { continue; }
        let index = state_index(e, id, node.doc);
        if index < 0 { continue; }
        let state .= e.views[index];
        let doc = e.docs[node.doc];
        let text = if e.doc == node.doc { active_text(e)[..] } else { stored_text(doc) };
        let at = hx::cursor(text, stored_ranges(state)[state.primary]);
        let opts = display_options(e.config, doc);
        follow_cursor(text, node.vp, opts, node.area, at);
        node.vp.refresh = tui::ViewRefresh.Automatic;
        state.vp = node.vp;
    }
}

// helix_view::align_view after opening a location. The column of a long
// line stays out of view until the next command.
fn center_jump(e: Editor&) {
    scroll(e, keys::Scroll.AlignCenter);
    e.follow = false;
}

fn scroll(e: Editor&, command: keys::Scroll) {
    var opts = display_options(e.config, e.docs[e.doc]);
    let node .= e.tree.nodes[e.tree.focus];
    let text = near_text(e, count(e));
    note_unseen(opts, text);
    tui::measure_viewport(text, node.vp, opts, node.area);
    let vp .= node.vp;
    let height = max(1, vp.height);
    match command {
        AlignTop => { tui::align_view(text, vp, opts, cursor(e), 0); },
        AlignCenter => { tui::align_view(text, vp, opts, cursor(e), (height-1)/2); },
        AlignBottom => { tui::align_view(text, vp, opts, cursor(e), height-1); },
        AlignMiddle => {
            if !tui::wraps(vp.width, opts) {
                vp.left = max(0, hx::visual_col(text, cursor(e), opts.tab_width, opts.revision)-vp.width/2);
            }
        },
        Rows s => { scroll_by(e, text, vp, opts, count(e), s.down, false); },
        Page s => { scroll_by(e, text, vp, opts, height, s.down, s.cursor); },
        HalfPage s => { scroll_by(e, text, vp, opts, height/2, s.down, s.cursor); },
    }
    e.follow = true;
}

fn scroll_by(e: Editor&, text: const u8[:], vp: tui::Viewport&, opts: const tui::Options&, rows: i64, down: bool,
             move_cursor: bool) {
    let at = cursor(e);
    let height = max(1, vp.height);
    let delta = if down { rows } else { -rows };
    tui::scroll_rows(text, vp, opts, delta);
    let extend = e.mode == Mode.Select;
    if move_cursor {
        for &r in e.ranges { r = tui::move_visual(text, r, delta, extend, vp, opts); }
        normalize(e);
        return;
    }
    // Scrolling keeps the cursors until the primary one crosses the
    // scrolloff boundary. Only that range then moves.
    let off = min(opts.scrolloff, (height-1)/2);
    let row = if down { off } else { height-off-1 };
    let head = tui::scroll_boundary(text, vp, opts, row, down);
    if if down { head > at } else { head < at } {
        let anchor = if extend { e.ranges[e.primary].anchor } else { head };
        e.ranges[e.primary] = hx::range(anchor, head);
        normalize(e);
    }
}

// Equal column pairs travel along the same rows when they have the
// same signed height and starting row modulo that height. Sweep their
// targets once, resetting the remaining count at each source. A separate
// counter identifies the last successful copy of the primary range.
struct CopySource {
    anchor: i64, head: i64, row: i32, delta: i32, primary: bool,
}

fn copy_height(src: CopySource) -> i64 {
    let delta: i64 = src.delta;
    return abs(delta)+1;
}

fn copy_less(a: CopySource, b: CopySource, forward: bool) -> bool {
    let max_a = max(a.anchor, a.head);
    let max_b = max(b.anchor, b.head);
    if max_a != max_b { return max_a < max_b; }
    if a.anchor != b.anchor { return a.anchor < b.anchor; }
    if a.head != b.head { return a.head < b.head; }
    if a.delta != b.delta { return a.delta < b.delta; }
    let h = copy_height(a);
    let ra = a.row%h;
    let rb = b.row%h;
    if ra != rb { return ra < rb; }
    return if forward { a.row < b.row } else { a.row > b.row };
}

struct CopyLine { row: i64 = -2, byte: i64 = 0 }

fn copy_start(text: const u8[:], state: CopyLine&, row: i64, revision: i64) -> i64 {
    if row == state.row+1 { state.byte = hx::next_line(text, state.byte); }
    else if row == state.row-1 { state.byte = hx::line_start(text, state.byte-1); }
    else if row != state.row { state.byte = hx::line_pos(text, row, revision); }
    state.row = row;
    return state.byte;
}

// The source groups are sorted by their furthest column. A line
// ending before this column cannot supply a copy in any later group.
// Mark those rows and compress chains of fully excluded 64-row blocks.
// A position inside a tab or wide grapheme is not an end-of-line miss.
struct ShortRows { mask: u64 = 0, skip: i32 = 1 }

fn short_column(text: const u8[:], c: hx::Column, target: i64) -> bool {
    if c.visual >= target { return false; }
    return c.byte == text.len || text[c.byte] == '\n' ||
        (text[c.byte] == '\r' && c.byte+1 < text.len && text[c.byte+1] == '\n');
}

fn copy_candidate(blocks: ShortRows[:], row: i64, forward: bool) -> i64 {
    const ALL: u64 = 0xffffffffffffffff;
    let index = row>>6;
    let bit = row&63;
    let mask = if forward { ALL<<bit } else { ALL>>(63-bit) };
    let available = ~blocks[index].mask & mask;
    if available != 0 {
        return index*64+(if forward { ctz(available) } else { 63-clz(available) });
    }
    let step = if forward { 1 } else { -1 };
    let first = index+step;
    var at = first;
    while at >= 0 && at < blocks.len && blocks[at].mask == ALL {
        at += step*blocks[at].skip;
    }
    var i = first;
    while i != at {
        let next = i+step*blocks[i].skip;
        blocks[i].skip = abs(at-i) as i32;
        i = next;
    }
    if at < 0 || at >= blocks.len { return -1; }
    let bits = ~blocks[at].mask;
    return at*64+(if forward { ctz(bits) } else { 63-clz(bits) });
}

fn copy_targets(text: const u8[:], sources: const CopySource[:], forward: bool, n: i64,
                tab: i64, revision: i64, selected: hx::Range&, limit: i64,
                out: hx::Range[>..]&) -> bool {
    let lines = hx::line_count(text, revision);
    var a = CopyLine {};
    var b = CopyLine {};
    var short: ShortRows[>..] = [];
    var misses = 0;
    var i = 0;
    while i < sources.len {
        let src = sources[i];
        let height = copy_height(src);
        let step = if forward { height } else { -height };
        var past = i+1;
        while past < sources.len {
            let item = sources[past];
            if item.anchor != src.anchor || item.head != src.head || item.delta != src.delta ||
               (item.row-src.row)%height != 0 { break; }
            past += 1;
        }
        var pending = 0;
        var primary = 0;
        var row: i64 = src.row;
        while i < past || pending > 0 {
            if pending == 0 { row = sources[i].row; }
            while i < past && sources[i].row == row {
                pending = n;
                if sources[i].primary { primary = n; }
                i += 1;
            }
            row += step;
            if src.delta == 0 && short.len > 0 && row < lines {
                row = copy_candidate(short, max(0, row), forward);
                if row < 0 { break; }
            }
            let ar = max(0, row);
            let hr = max(0, row+src.delta);
            if ar >= lines || hr >= lines { break; }
            let left_start = copy_start(text, a, ar, revision);
            let right_start = if hr == ar { left_start } else { copy_start(text, b, hr, revision) };
            let left = hx::column_at_visual(text, left_start, src.anchor, tab, revision);
            let right = if hr == ar && src.head == src.anchor { left }
                        else { hx::column_at_visual(text, right_start, src.head, tab, revision) };
            if left.visual == src.anchor && right.visual == src.head {
                let r = hx::put_cursor(text, hx::point(left.byte), right.byte, true, true);
                if out.len >= limit {
                    var first = 0;
                    hx::normalize(out, first);
                    if out.len >= limit { return false; }
                }
                out.push(r);
                pending -= 1;
                if primary > 0 { selected = r; primary -= 1; }
            } else if src.delta == 0 && past < sources.len &&
                      (short_column(text, left, src.anchor) || short_column(text, right, src.head)) {
                // Avoid allocating a document-wide index for a handful
                // of short lines. Earlier misses can be learned later.
                misses += 1;
                if misses == 64 { short.resize((lines+63)/64, ShortRows {}); }
                if short.len > 0 { short[ar>>6].mask |= 1 << (ar&63); }
            }
            if ar == 0 && hr == 0 { break; }
        }
        i = past;
    }
    return true;
}

// Merge the sorted sequences directly. The originals and copies might
// each fit the selection arena even when a temporary concatenation cannot.
fn combine_copies(original: const hx::Range[:], copies: hx::Range[:], limit: i64,
                  out: hx::Range[>..]&) -> bool {
    sort(copies) { a, b => hx::lo(a) < hx::lo(b) };
    var a = 0;
    var b = 0;
    while a < original.len || b < copies.len {
        var next = hx::Range {};
        if b == copies.len || (a < original.len && hx::lo(original[a]) <= hx::lo(copies[b])) {
            next = hx::range(original[a].anchor, original[a].head);
            a += 1;
        } else { next = copies[b]; b += 1; }
        if out.len > 0 && hx::overlaps(out[out.len-1], next) {
            out[out.len-1] = hx::merge(out[out.len-1], next);
        } else {
            if out.len == limit { return false; }
            out.push(next);
        }
    }
    return true;
}

fn copy_selection(e: Editor&, forward: bool) {
    let tab = e.docs[e.doc].tab_width;
    let revision = e.docs[e.doc].revision;
    var sources: CopySource[>..] = [];
    for r, i in e.ranges {
        let anchor = if r.anchor < r.head { r.anchor } else { hx::prev_grapheme(active_text(e), r.anchor, true) };
        let cursor = hx::cursor(active_text(e), r, true);
        let a = hx::visual_coords_at_pos(active_text(e), anchor, tab, revision);
        let h = if anchor == cursor { a } else { hx::visual_coords_at_pos(active_text(e), cursor, tab, revision) };
        // Byte offsets in one document are bounded below 1 GiB, so row
        // indices and their differences fit signed 32-bit words.
        sources.push(CopySource { anchor: a.col, head: h.col, row: a.row as i32,
                                  delta: (h.row-a.row) as i32, primary: i == e.primary });
    }
    sort(sources) { a, b => copy_less(a, b, forward) };
    var selected = e.ranges[e.primary];
    var copies: hx::Range[>..] = [];
    var result: hx::Range[>..] = [];
    let limit = selection_limit();
    if !copy_targets(active_text(e), sources, forward, count(e), tab, revision, selected, limit, copies) ||
       !combine_copies(e.ranges, copies, limit, result) {
        let _ = edit_failure(e, hx::EditFailure.Selection);
        return;
    }
    e.primary = 0;
    for r, i in result {
        if hx::overlaps(r, selected) { e.primary = i; break; }
    }
    e.ranges.clear();
    e.ranges.append(result);
    normalize(e);
}

struct LineBounds { start: i64 = 0, past: i64 = 0 }
struct LineTarget {
    source: i64 = -1,
    delta: i64 = 0,
    row: i64 = 0,
    bounds: LineBounds = LineBounds {},
}

fn shifted_line(text: const u8[:], source: LineBounds, delta: i64, revision: i64,
                target: LineTarget&) -> LineBounds {
    if delta == 0 { return source; }
    if target.source == source.start {
        if target.delta == delta { return target.bounds; }
    } else {
        target.source = source.start;
        target.row = hx::line_number(text, source.start, revision);
    }
    target.delta = delta;
    let row = max(0, target.row+delta);
    target.bounds = LineBounds {
        start: hx::line_pos(text, row, revision),
        past: hx::line_pos(text, row+1, revision),
    };
    return target.bounds;
}

struct Lines { first: LineBounds, last: LineBounds }

// The lines that hold the ends of a range, as half-open intervals. A
// selection ending at the start of a line belongs to the preceding row. Its
// final byte identifies that row even inside a CRLF or emoji.
fn lines_of(text: const u8[:], r: hx::Range, line: hx::LineCursor&, revision: i64) -> Lines {
    let _ = hx::seek_line(text, line, hx::lo(r), revision);
    let first = LineBounds { start: line.start, past: min(line.lf+1, text.len) };
    if hx::hi(r) > first.past { let _ = hx::seek_line(text, line, hx::hi(r)-1, revision); }
    Lines { first, LineBounds { start: line.start, past: min(line.lf+1, text.len) } }
}

fn select_line_bounds(text: const u8[:], ranges: hx::Range[:], revision: i64) {
    var line = hx::LineCursor {};
    for &r in ranges {
        let lines = lines_of(text, r, line, revision);
        r = hx::with_direction(hx::range(lines.first.start, lines.last.past), r.head >= r.anchor);
    }
}

fn shrink_to_line_bounds(text: const u8[:], ranges: hx::Range[:], revision: i64) {
    var line = hx::LineCursor {};
    for &r in ranges {
        let lines = lines_of(text, r, line, revision);
        if lines.first.start == lines.last.start { continue; }
        let a = if hx::lo(r) == lines.first.start { lines.first.start } else { lines.first.past };
        let b = if hx::hi(r) == lines.last.past { lines.last.past } else { lines.last.start };
        r = hx::with_direction(hx::range(a, b), r.head >= r.anchor);
    }
}

// Grow to whole lines, then by more lines. A directed selection grows and
// shrinks at its head.
fn select_lines(text: const u8[:], ranges: hx::Range[:], directed: bool, n: i64, below: bool, revision: i64) {
    var line = hx::LineCursor {};
    var target = LineTarget {};
    var remaining = n;
    for &r in ranges {
        let lines = lines_of(text, r, line, revision);
        // select_line_impl captures one mutable count across all ranges.
        // extend_line_impl instead starts each range with the full count.
        if !directed { remaining = n; }
        if hx::lo(r) != lines.first.start || hx::hi(r) != lines.last.past { remaining = max(0, remaining-1); }
        let down = if directed { r.head >= r.anchor } else { below };
        let anchor = if down { lines.first } else { lines.last };
        let head = if down { lines.last } else { lines.first };
        let dest = shifted_line(text, head, if below { remaining } else { -remaining }, revision, target);
        r = if dest.start > anchor.start || (dest.start == anchor.start && below) {
            hx::range(anchor.start, dest.past)
        } else { hx::range(anchor.past, dest.start) };
    }
}

// Ranges are already sorted, nonoverlapping and grapheme aligned.
// Only a final EOF point can grow on entry to Select mode, and only
// the range immediately before it can then overlap it.
fn enter_select_mode(e: Editor&) {
    e.mode = Mode.Select;
    let last = e.ranges.len-1;
    let r = e.ranges[last];
    if r.anchor != r.head || r.head != hx::live.size { return; }
    let grown = hx::range(hx::prev_grapheme(active_text(e), r.head), r.head);
    if last > 0 && hx::overlaps(e.ranges[last-1], grown) {
        e.ranges[last-1] = hx::merge(e.ranges[last-1], grown);
        e.ranges.pop_n(1);
        e.primary = min(e.primary, last-1);
    } else { e.ranges[last] = grown; }
}

fn rotate_primary(e: Editor&, forward: bool) {
    let len = e.ranges.len;
    // Helix saturates len-count before wrapping it. Counts at or above
    // the range count leave the primary selection unchanged.
    let step = if forward { count(e) } else { max(0, len-count(e)) };
    e.primary = (e.primary+step)%len;
}

fn remove_primary(e: Editor&) {
    let len = e.ranges.len;
    if len < 2 { fail(e, "no selections remaining"); return; }
    for i in e.primary..len-1 { e.ranges[i] = e.ranges[i+1]; }
    e.ranges.pop_n(1);
    e.primary = min(e.primary, len-2);
}

fn trim_selections(e: Editor&) {
    var kept: hx::Range[>..] = [];
    for r in e.ranges {
        // Trim Unicode whitespace scalars before aligning graphemes.
        // A combining mark attached to a space remains selected.
        let a = hx::skip_space(active_text(e), hx::lo(r), hx::hi(r));
        let b = hx::trim_space_end(active_text(e), a, hx::hi(r));
        if a < b { kept.push(hx::with_direction(hx::range(a, b), r.head >= r.anchor)); }
    }
    if kept.len == 0 { select(e, hx::point(cursor(e))); return; }
    let primary = e.ranges[e.primary];
    e.primary = kept.len-1;
    for r, i in kept {
        if hx::overlaps(r, primary) { e.primary = i; break; }
    }
    e.ranges.clear();
    e.ranges.append(kept);
}

fn selection_command(e: Editor&, command: keys::Selection) {
    let n = count(e);
    let revision = e.docs[e.doc].revision;
    // Those that keep the boundaries of the selections, remove ranges or
    // install a normalized one need no realignment.
    let aligned = match command {
        SelectMode => { enter_select_mode(e); true },
        ExitSelectMode => { exit_select(e); return; },
        All => { select(e, hx::range(0, hx::live.size)); true },
        KeepPrimary => {
            let r = e.ranges[e.primary];
            select(e, hx::range(r.anchor, r.head));
            true
        },
        RemovePrimary => { remove_primary(e); true },
        Rotate s => { rotate_primary(e, s.forward); true },
        First => { e.primary = 0; true },
        Last => { e.primary = e.ranges.len-1; true },
        Flip => { for &r in e.ranges { r = hx::flip(r); } true },
        Forward => { for &r in e.ranges { r = hx::with_direction(r, true); } true },
        SplitLines => {
            if !hx::split_lines_bounded(active_text(e), e.ranges, e.primary, selection_limit()) {
                let _ = edit_failure(e, hx::EditFailure.Selection);
            }
            false
        },
        Merge => { hx::merge_ranges(e.ranges, e.primary); false },
        MergeConsecutive => { hx::merge_consecutive_ranges(e.ranges, e.primary); false },
        Collapse => {
            for &r in e.ranges {
                let text, base = text_around(e, hx::point(r.head));
                r = hx::point(base+hx::cursor(text, shifted(r, -base), true));
            }
            false
        },
        Copy s => { copy_selection(e, s.down); false },
        Trim => { trim_selections(e); false },
        ExtendLine => {
            let main = e.ranges[e.primary];
            select_lines(near_text(e, n), e.ranges, false, n, main.head >= main.anchor, revision);
            false
        },
        ExtendLines s => { select_lines(near_text(e, n), e.ranges, false, n, s.down, revision); false },
        SelectLines s => { select_lines(near_text(e, n), e.ranges, true, n, s.down, revision); false },
        LineBounds => { select_line_bounds(near_text(e, n), e.ranges, revision); false },
        ShrinkToLineBounds => { shrink_to_line_bounds(near_text(e, n), e.ranges, revision); false },
    };
    if aligned { selection_moved(e); } else { normalize(e); }
}
