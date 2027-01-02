namespace svc;

import lsp.result;
import core.snippets;
import lsp.buffer;
import lsp.registry;
import stdx.path;
import lsp.view_events;

// Only the latest request for a name can open the prompt.
struct RenameTarget {
    provider: i64 = 0, version: i64 = -1,
    cursor: i64 = -1, start: i64 = -1, end: i64 = -1,
    pending: bool = false, request: i64 = 0,
}
var rename_target = RenameTarget {};

fn focused(cursor: i64, start: i64, end: i64) -> bool {
    rename_target.version == buffer.version && rename_target.cursor == cursor &&
    rename_target.start == start && rename_target.end == end
}

var focus_view: i64 = -1;
var focus_cursor: i64 = 0;
var focus_start: i64 = 0;
var focus_end: i64 = 0;

fn focus(cursor: i64, start: i64, end: i64, view: i64 = -1, moved: bool = false) {
    // Another view of the same document ends a snippet as well.
    if view >= 0 && focus_view >= 0 && view != focus_view { leave_snippet(); }
    focus_view = max(-1, view);
    place_cursor(foreground, focus_view, cursor, start, end, true, moved);
    focus_cursor = cursor;
    focus_start = start;
    focus_end = end;
    if rename_target.pending && !focused(cursor, start, end) {
        rename_target = RenameTarget {};
    }
}
// These two values describe the next foreground snapshot only. Hidden
// documents retain their own workspace decisions when focus changes.
var trusted = false;
var servers_allowed = true;
// Helix reads the configuration of open documents again on :config-reload
// without starting or stopping any server.
var reconfiguring = false;
// The decision for the workspace of the current directory.
var workspace_trusted = false;

fn trust_workspace(allow: bool) { workspace_trusted = allow; }

fn trust(allow: bool, servers: bool = true) {
    trusted = allow;
    servers_allowed = servers;
}
var active = snippet::Active {};
var inserted_version: i64 = -1;
var placeholder_pending = false;
var snippet_boundary = false;

// SelectionDidChange in helix-term/src/handlers/snippet.rs. Installing a
// tabstop itself runs before the snippet becomes active. In particular,
// a zero-width stop at its end may cover the following grapheme until the
// user moves the selection or changes the document.
fn snippet_selection(ranges: const hx::Range[:]) {
    if !snippet::running(active) { return; }
    if snippet::valid_selection(active, ranges) { snippet_boundary = false; return; }
    if snippet_boundary {
        var expected: hx::Range[>..] = [];
        snippet::selections(active, expected);
        var primary = 0;
        hx::ensure_invariants(snapshot_text(), expected, primary);
        if expected.len == ranges.len {
            var same = true;
            for r, i in ranges {
                if r.anchor != expected[i].anchor || r.head != expected[i].head { same = false; break; }
            }
            if same { return; }
        }
    }
    leave_snippet();
}

fn leave_snippet() {
    if snippet::running(active) { event::request_redraw(redraw); }
    snippet::clear(active);
    placeholder_pending = false;
    snippet_boundary = false;
}

// Only the first literal key after entering a placeholder replaces its
// default. Motion or an unrelated selection change leaves the text intact.
fn before_insert(ranges: const hx::Range[:], primary: i64, printable: bool) -> bool {
    if !placeholder_pending { return false; }
    placeholder_pending = false;
    if !printable || !snippet::running(active) || busy() { return false; }
    var stops: hx::Range[>..] = [];
    snippet::selections(active, stops);
    if stops.len != ranges.len || stops.len == 0 { return false; }
    var previous = 0;
    for stop, i in stops {
        if stop.anchor < previous || stop.head > buffer.length { return false; }
        if hx::lo(ranges[i]) != stop.anchor { return false; }
        if stop.head > stop.anchor && hx::hi(ranges[i]) != stop.head { return false; }
        previous = stop.head;
    }
    var removed = 0;
    for stop in stops {
        if stop.head > stop.anchor { edit(stop.anchor, stop.head, ""); }
        select(hx::point(stop.anchor - removed));
        removed += stop.head - stop.anchor;
    }
    result.primary = primary;
    true
}

fn document() -> lsp::Document {
    lsp::Document { snapshot_text(), snapshot_rows(), buffer.encoding }
}

fn indentation(tab_width: i64, spaces: bool) {
    buffer.tab_width = max(1, tab_width);
    buffer.spaces = spaces;
}

fn selections(ranges: const hx::Range[:], primary: i64, selecting: bool, count: i64) {
    buffer.ranges.clear();
    buffer.ranges.append(ranges);
    buffer.primary = clamp(primary, 0, max(0, ranges.len - 1));
    buffer.selecting = selecting;
    buffer.count = max(count, 1);
}

fn update_buffer(pathname: const u8[:], text: const u8[:], language: const u8[:],
                 cwd: const u8[:], switched: bool, edits: const diff::Change[:] = [], editor_revision: i64 = -1,
                 live: bool = false) {
    if switched {
        snippet::clear(active);
        placeholder_pending = false;
        dismiss();
        buffer.path.clear();
        buffer.path.append(pathname);
        buffer.uri.clear();
        if pathname.len > 0 { lsp::encode_uri(pathname, buffer.uri); }
        buffer.language.clear();
        buffer.language.append(language);
        buffer.cwd.clear();
        buffer.cwd.append(cwd);
        let spec = lsp::language(language);
        buffer.tab_width = spec.tab_width;
        buffer.spaces = spec.spaces;
    } else if snippet::running(active) && inserted_version != buffer.version {
        placeholder_pending = false;
        snippet_boundary = false;
        if edits.len > 0 { snippet::map_changes(active, buffer.length, edits, text); }
        else {
            var changes: diff::Change[>..] = [];
            diff::compare_ropes(snapshot_text(), text, changes);
            snippet::map_changes(active, buffer.length, changes, text);
        }
    }
    inserted_version = -1;
    buffer.ranges.clear();
    buffer.primary = 0;
    buffer.selecting = false;
    buffer.count = 1;
    refresh_snapshot(text, edits, 0, live);
    buffer.version = revision();
    buffer.editor_revision = editor_revision;
}

fn tabstop(forward: bool, cursor: i64) -> bool {
    if !snippet::running(active) || !snippet::valid(active, cursor) {
        snippet::clear(active);
        placeholder_pending = false;
        return false;
    }
    if !snippet::advance(active, forward) {
        // Moving backwards from the first stop ends the session.
        snippet::clear(active);
        placeholder_pending = false;
        event::request_redraw(redraw);
        return true;
    }
    result.primary = snippet::primary(active, cursor);
    snippet::selections(active, result.selections);
    placeholder_pending = snippet::running(active);
    snippet_boundary = placeholder_pending;
    if !placeholder_pending { snippet::clear(active); }
    event::request_redraw(redraw);
    true
}
