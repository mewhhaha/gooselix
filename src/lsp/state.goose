// The active document snapshot is shared by the LSP, DAP and Git handlers.
// Version numbers are monotonic across file switches as well as local edits.
namespace svc;

import lsp.result;
import core.snippets;
import lsp.registry;
import stdx.path;

root struct Buffer {
    path: u8[>..] = [], uri: u8[>..] = [], language: u8[>..] = [], cwd: u8[>..] = [],
    text: u8[>..] = [], starts: i64[>..] = [],
    version: i64 = 0,
    encoding: lsp::OffsetEncoding = lsp::OffsetEncoding.Utf16,
    tab_width: i64 = 4, spaces: bool = true,
    ranges: hx::Range[>..] = [],
    primary: i64 = 0, selecting: bool = false, count: i64 = 1,
}

var buffer = Buffer {};
var next_revision: i64 = 1;

fn revision() -> i64 {
    let v = next_revision;
    next_revision++;
    v
}

struct RenameTarget {
    provider: i64 = 0, version: i64 = -1,
    cursor: i64 = -1, start: i64 = -1, end: i64 = -1,
    pending: bool = false,
}
var rename_target = RenameTarget {};

fn focused(cursor: i64, start: i64, end: i64) -> bool {
    rename_target.version == buffer.version && rename_target.cursor == cursor &&
    rename_target.start == start && rename_target.end == end
}

var focus_cursor: i64 = 0;
var focus_start: i64 = 0;
var focus_end: i64 = 0;

fn focus(cursor: i64, start: i64, end: i64) {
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
var server_config_changed = false;

fn trust(allow: bool, servers: bool = true) {
    trusted = allow;
    servers_allowed = servers;
}
var active = snippet::Active {};
var inserted_version: i64 = -1;
var placeholder_pending = false;

// Only the first literal key after entering a placeholder replaces its
// default. Motion or an unrelated selection change leaves the text intact.
fn before_insert(ranges: const hx::Range[:], printable: bool) -> bool {
    if !placeholder_pending { return false; }
    placeholder_pending = false;
    if !printable || !snippet::running(active) || busy() { return false; }
    var stops: hx::Range[>..] = [];
    snippet::selections(active, stops);
    if stops.len != ranges.len || stops.len == 0 { return false; }
    var previous = 0;
    for stop, i in stops {
        if stop.anchor < previous || stop.head > buffer.text.len { return false; }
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
    true
}

fn document() -> lsp::Document {
    lsp::Document { buffer.text, buffer.starts, buffer.encoding }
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
                 cwd: const u8[:], switched: bool) {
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
        var changes: diff::Change[>..] = [];
        diff::compare_ropes(buffer.text, text, changes);
        snippet::map_changes(active, changes);
    }
    inserted_version = -1;
    buffer.ranges.clear();
    buffer.primary = 0;
    buffer.selecting = false;
    buffer.count = 1;
    buffer.text.clear();
    buffer.text.append(text);
    buffer.version = revision();
    lsp::index_document(buffer.text, buffer.starts);
}

fn tabstop(forward: bool, cursor: i64) -> bool {
    if !snippet::valid(active, cursor) { snippet::clear(active); return false; }
    if !snippet::advance(active, forward) { return false; }
    result.primary = snippet::primary(active, cursor);
    snippet::selections(active, result.selections);
    placeholder_pending = snippet::running(active);
    if !placeholder_pending { snippet::clear(active); }
    event::request_redraw(redraw);
    true
}
