// helix-term/src/commands.rs -- search, select, split and filter.
namespace editor;
import std;
import core.search;
import core.search.preview;
import platform.linux;
import core.line_ending;
import core.position;
import term.commands.movement;
import term.ui.formatter;
import core.selection;
import view.document;
import view.editor;
import view.graphics;
import view.register;
import term.commands.typed;

// Prompt history is pushed before validating the pattern. Only a
// successful search changes which register n and N use by default.
fn push_pattern(e: Editor&, name: i64, pattern: const u8[:]) -> bool {
    var msg: u8[>..] = [];
    if reg::push(e.registers, name, pattern, msg) { return true; }
    fail(e, msg);
    return false;
}

fn set_pattern(e: Editor&, name: i64, pattern: const u8[:]) {
    if !push_pattern(e, name, pattern) { return; }
    e.registers.last_search = name;
    var msg: u8[>..] = [];
    msg.append("register '");
    push_utf8(msg, name);
    format(msg, "' set to '", pattern, "'");
    message(e, msg);
}

fn is_regex_prompt(kind: const u8[:]) -> bool {
    return kind == "search" || kind == "rsearch" || kind == "select_regex" ||
        kind == "split_selection" || kind == "keep_selections" || kind == "remove_selections";
}

fn restore_prompt_ranges(e: Editor&) {
    if e.prompt_ranges.len == 0 { return; }
    e.ranges.clear();
    e.ranges.append(e.prompt_ranges);
    e.primary = e.prompt_primary;
}

fn restore_prompt_view(e: Editor&) {
    let vp .= e.tree.nodes[e.tree.focus].vp;
    vp.top = e.prompt_top;
    vp.left = e.prompt_left;
    vp.wrap_offset = e.prompt_wrap;
    vp.virtual_offset = e.prompt_virtual;
    e.follow = false;
}

// View::ensure_cursor_in_view_center uses the full viewport for each
// individual hit. Normal scrolloff is applied after the command. Keep
// the offset current even when the next key arrives before a redraw.
struct SearchLine { bounds: hx::LineCursor = hx::LineCursor {}, row: i64 = -1 }

fn center_search_hit(e: Editor&, opts: const tui::Options&, line: SearchLine&) {
    if e.tree.focus == 0 { return; }
    let node .= e.tree.nodes[e.tree.focus];
    if line.row < 0 { tui::measure_viewport(active_text(e), node.vp, opts, node.area); }
    let at = cursor(e);
    // Geometry and document text stay fixed throughout a counted search.
    // Reuse the current line and recognize adjacent rows by their LF gap.
    let before = line.bounds;
    if hx::seek_line(active_text(e), line.bounds, at, opts.revision) {
        if line.row >= 0 && before.lf+1 == line.bounds.start { line.row += 1; }
        else if line.row >= 0 && line.bounds.lf+1 == before.start { line.row -= 1; }
        else { line.row = hx::line_number(active_text(e), at, opts.revision); }
    }
    let row = line.row;
    let vp = node.vp;
    let height = max(1, vp.height);
    let wrapped = tui::wraps(vp.width, opts);
    var outside = row < vp.top || row >= vp.top+height;
    if wrapped && !outside {
        let start = tui::visual_offset(active_text(e), vp, opts, 0);
        let past = tui::visual_offset(active_text(e), vp, opts, height);
        outside = at < start.byte || (past.moved == height && at >= past.byte);
    }
    if outside { tui::align_view(active_text(e), node.vp, opts, at, (height-1)/2); }
    else if !wrapped {
        let column = hx::column_at_byte(active_text(e), line.bounds.start, at, opts.tab_width, opts.revision).visual;
        node.vp.left = tui::scroll_to(vp.left, column, max(1, vp.width), 0);
    }
}

fn move_search(e: Editor&, direction: i64, extend: bool, times: i64) -> bool {
    let limit = selection_limit();
    let original = e.primary;
    var saved: hx::Range[>..] = [];
    var viewport = tui::Viewport {};
    // Up to one new range per hit. Retain the initial state only when
    // this count could exceed the range array's capacity.
    if extend && times > limit-e.ranges.len {
        saved.append(e.ranges);
        if e.tree.focus != 0 { viewport = e.tree.nodes[e.tree.focus].vp; }
    }
    let opts = display_options(e.config, e.docs[e.doc]);
    var line = SearchLine {};
    var displaced: hx::Range[>..] = [];
    var remaining = times;
    var previous = 0;
    var primary = -1;
    var view = tui::Viewport {};
    var snapshot: hx::Range[>..] = [];
    while remaining > 0 {
        remaining -= 1;
        let before = e.ranges[e.primary];
        let length = e.ranges.len+displaced.len;
        if !hx::search_buffered(active_text(e), e.ranges, e.primary, direction, extend, e.config.wrap_search, displaced) { break; }
        if e.ranges.len+displaced.len > limit {
            e.ranges.clear();
            e.ranges.append(saved);
            e.primary = original;
            if e.tree.focus != 0 { e.tree.nodes[e.tree.focus].vp = viewport; }
            fail(e, "Too many selections for this build");
            return false;
        }
        center_search_hit(e, opts, line);
        let after = e.ranges[e.primary];
        if e.ranges.len+displaced.len == length && after == before { break; }
        // Large counts can wrap millions of times. At a wrap the reverse
        // cache is empty. If the selection and viewport also repeat, skip
        // full cycles and retain the same final viewport and wrap notice.
        if times < 32 || !hx::search_wrapped { continue; }
        if direction > 0 && hx::lo(after) > hx::lo(before) { continue; }
        if direction < 0 && hx::lo(after) < hx::lo(before) { continue; }
        hx::finish_search(e.ranges, displaced);
        let vp = if e.tree.focus == 0 { tui::Viewport {} } else { e.tree.nodes[e.tree.focus].vp };
        if e.primary == primary && vp == view && e.ranges == snapshot {
            remaining %= previous-remaining;
        } else {
            snapshot.clear();
            snapshot.append(e.ranges);
            primary = e.primary;
            previous = remaining;
            view = vp;
        }
    }
    hx::finish_search(e.ranges, displaced);
    return true;
}

// Yield during an interactive regex preview. The previous complete
// result remains visible until every original range has been examined.
// Validation, register reads and the headless driver require a final result.
const REGEX_SLICE_NS = 2000000;

fn cancel_regex_preview(e: Editor&) {
    e.regex.doc = -1;
    e.scan_ranges.clear();
}

fn pending_regex(e: const Editor&) -> bool {
    e.regex.doc >= 0 && e.regex.progress == hx::MatchProgress.Pending
}

// A suspended matcher owns the work queues of the prepared program.
// Re-preparing even the same expression relinquishes those queues.
fn current_regex(e: const Editor&) -> bool {
    e.regex.doc >= 0 && e.regex.doc == e.doc && e.regex.revision == e.docs[e.doc].revision &&
    e.regex.generation == hx::search_generation && e.prompt_ranges.len > 0
}

fn publish_motion(e: Editor&) {
    if e.regex.hit.end > 0 {
        var displaced: hx::Range[>..] = [];
        hx::accept_motion(active_text(e), e.ranges, e.primary, e.regex.hit, e.mode == Mode.Select, displaced, true);
        hx::finish_search(e.ranges, displaced);
        if e.ranges.len > selection_limit() {
            restore_prompt_ranges(e);
            fail(e, "Too many selections for this build");
            return;
        }
        let opts = display_options(e.config, e.docs[e.doc]);
        var line = SearchLine {};
        center_search_hit(e, opts, line);
    }
    ensure_cursor(e);
}

// Preview and validation consume the same iterator. Keep the final hit or
// compact ranges until validation so the jump can record the original
// selection even if a preview has already been painted.
fn advance_regex_preview(e: Editor&, deadline: i64, commit: bool) -> bool {
    let motion = e.regex.motion.direction != 0;
    if e.regex.progress == hx::MatchProgress.Pending {
        if motion {
            let hit = hx::motion_hit(active_text(e), hx::search_program, hx::search_machine,
                                     hx::search_reverse, e.regex.motion, deadline);
            if hit.start == -2 { return false; }
            e.regex.hit = hit;
            e.regex.progress = hx::MatchProgress.Complete;
        } else {
            e.regex.progress = hx::preview_matches(active_text(e), e.prompt_ranges, e.scan_ranges,
                                e.regex.scan, e.regex.bounds, selection_limit(), deadline);
            if e.regex.progress == hx::MatchProgress.Pending { return false; }
        }
    }

    let overflow = e.regex.progress == hx::MatchProgress.Overflow;
    if commit || motion || overflow || e.scan_ranges.len == 0 { restore_prompt_ranges(e); }
    e.follow = true;
    if commit { push_jump(e); }
    if motion {
        if commit { e.registers.last_search = selected_register(e, '/'); }
        publish_motion(e);
        return true;
    }
    if overflow {
        if commit { fail(e, "Too many selections for this build"); }
    } else if e.scan_ranges.len == 0 {
        if commit {
            fail(e, if e.regex.scan.action == hx::RegexAction.Select { "nothing selected" }
                   else { "no selections remaining" });
        }
    } else {
        e.primary = 0;
        hx::publish_preview(e.prompt_ranges, e.scan_ranges, e.ranges);
    }
    ensure_cursor(e);
    return true;
}

fn regex_preview_tick(e: Editor&, deadline: i64) -> bool {
    if !pending_regex(e) { return false; }
    if !current_regex(e) || e.prompt_kind.len == 0 {
        cancel_regex_preview(e);
        return false;
    }
    return advance_regex_preview(e, deadline, false);
}

fn matches_preview(e: const Editor&, pattern: const u8[:], direction: i64, action: hx::RegexAction) -> bool {
    if !current_regex(e) || e.regex.motion.direction != direction { return false; }
    if direction != 0 {
        if e.regex.motion.wrap != e.config.wrap_search { return false; }
    } else if e.regex.scan.action != action { return false; }
    return hx::last_search.valid && hx::last_search.pattern == pattern &&
           hx::last_search.smart == e.config.smart_case &&
           hx::last_search.crlf == (eol(e.docs[e.doc]) == "\r\n");
}

// A prompt update always begins at the saved selection. Validate the
// expression before recording a jump so invalid input never adds one.
fn query_regex(e: Editor&, kind: const u8[:], pattern: const u8[:], commit: bool) {
    if pattern.len == 0 { return; }
    let direction = if kind == "search" { 1 } else if kind == "rsearch" { -1 } else { 0 };
    let action = if kind == "select_regex" { hx::RegexAction.Select }
                 else if kind == "split_selection" { hx::RegexAction.Split }
                 else if kind == "remove_selections" { hx::RegexAction.Remove }
                 else { hx::RegexAction.Keep };
    if !commit || !matches_preview(e, pattern, direction, action) {
        cancel_regex_preview(e);
        var err: u8[>..] = [];
        let doc .= e.docs[e.doc];
        if !hx::prepare_query(active_text(e), pattern, e.config.smart_case, err, eol(doc), doc.revision) {
            restore_prompt_ranges(e);
            restore_prompt_view(e);
            if commit && !e.headless { show_popup(e, "Invalid regex", err); }
            return;
        }
        e.regex = RegexPreview { doc:e.doc, revision:doc.revision, generation:hx::search_generation, .. };
        if direction != 0 {
            let origin = e.prompt_ranges[e.prompt_primary];
            e.regex.motion = hx::begin_motion(active_text(e), origin, direction, e.config.wrap_search);
        } else { e.regex.scan.action = action; }
    }
    // Keep short previews synchronous. The view follows every one of them,
    // so scripted input waits for each preview to keep its result exact.
    let deadline = if commit || e.headless { 0 } else { clock_ns()+REGEX_SLICE_NS };
    let _ = advance_regex_preview(e, deadline, commit);
}

fn search_command(e: Editor&, cmd: const u8[:]) -> bool {
    if cmd == "search_selection" || cmd == "search_selection_detect_word_boundaries" {
        var pattern: u8[>..] = [];
        if !hx::selection_pattern_bounded(active_text(e), e.ranges, ends_with(cmd, "boundaries"), pattern, unix::document_limit()) {
            fail(e, "Search pattern exceeds the size limit for this build");
            return true;
        }
        set_pattern(e, selected_register(e, '/'), pattern);
        return true;
    }
    if cmd != "search_next" && cmd != "search_prev" && cmd != "extend_search_next" &&
        cmd != "extend_search_prev" && cmd != "make_search_word_bounded" { return false; }
    let name = selected_register(e, e.registers.last_search);
    var values = reg::Values {};
    read_register(e, name, values, 1);
    if values.items.len == 0 { return true; }
    let query = reg::get(values, 0);
    if cmd == "make_search_word_bounded" {
        var pattern: u8[>..] = [];
        let prefix = !starts_with(query, "\\b");
        let suffix = !ends_with(query, "\\b");
        var size = query.len;
        if prefix { size += 2; }
        if suffix { size += 2; }
        if size > unix::document_limit() {
            fail(e, "Search pattern exceeds the size limit for this build");
            return true;
        }
        if prefix { pattern.append("\\b"); }
        pattern.append(query);
        if suffix { pattern.append("\\b"); }
        if pattern != query { set_pattern(e, name, pattern); }
    } else {
        var err: u8[>..] = [];
        let direction = if ends_with(cmd, "next") { 1 } else { -1 };
        if hx::prepare_query(active_text(e), query, e.config.smart_case, err, eol(e.docs[e.doc]), e.docs[e.doc].revision) {
            if !move_search(e, direction, starts_with(cmd, "extend"), count(e)) { return true; }
        }
        if err.len > 0 {
            var msg: u8[>..] = [];
            format(msg, "Invalid regex: ", query);
            fail(e, msg);
        } else if hx::search_exhausted { fail(e, "No more matches"); }
        else if hx::search_wrapped { message(e, "Wrapped around document"); }
        normalize(e);
    }
    return true;
}
