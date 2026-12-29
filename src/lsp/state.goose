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

fn focus(cursor: i64, start: i64, end: i64) {
    if rename_target.pending && !focused(cursor, start, end) {
        rename_target = RenameTarget {};
    }
}
var trusted = false;
var trust_changed = false;

fn trust(allow: bool) {
    trust_changed = trust_changed || trusted != allow;
    trusted = allow;
}
var active = snippet::Active {};
var inserted_version: i64 = -1;

fn document() -> lsp::Document {
    lsp::Document { buffer.text, buffer.starts, buffer.encoding }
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
    buffer.version++;
    lsp::index_document(buffer.text, buffer.starts);
}

fn tabstop(forward: bool, cursor: i64) -> bool {
    if !snippet::valid(active, cursor) { snippet::clear(active); return false; }
    if !snippet::advance(active, forward) { return false; }
    snippet::selections(active, result.selections);
    if !snippet::running(active) { snippet::clear(active); }
    event::request_redraw(redraw);
    true
}
