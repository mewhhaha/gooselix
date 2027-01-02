// helix-term/src/handlers/completion/path.rs. A path completion targets
// filename prefixes in the same directory as the primary cursor only.
namespace svc;

import lsp.path_worker;
import core.chars;
import stdx.path;
import stdx.uri;
import stdx.env;
import core.completion;
import lsp.lib;
import lsp.state;
import lsp.result;

// PathEditContext shares a directory snapshot across all results. Keep
// read_dir order for ties. A filename can contain any byte except slash
// and NUL, but the upstream provider only admits valid UTF-8 strings.
struct PathOption {
    end: u32, letters: u32, mode: u16, matched: bool = true,
}

// Word completions and language server replies can refresh a path menu
// without changing its filter. Keep raw scores in read_dir order so the
// current provider weights and cutoff apply on every merge.
struct PathHit { index: u32, raw: i32 }
struct PathFilter {
    query: u8[..256] = "",
    first: i64, past: i64,
}
var path_filters: PathFilter[..8] = [];
var path_hits: PathHit[>..] = [];

const PATH_QUEUE: i64 = -2;
root struct PathListing {
    options: PathOption[>..] = [],
    names: u8[>..] = [],
    directory: u8[>..] = [],
    // The directory of the text before the cursor, which later keys keep.
    source: u8[>..] = [],
    // Column widths cover the whole directory, including filtered names.
    columns: i64[2] = [0;2],
    start: i64 = -1,
    // Word rows in a paged menu follow the path rows in provider order.
    // New packets must never shift those indices until the menu is rebuilt.
    count: i64 = 0,
}
var listing = PathListing {};


// An ASCII letter must occur in every matching ASCII path. Uppercase
// and lowercase share the same low five bits. Extra bits cause only a
// full fuzzy check. Let the Unicode matcher handle non-ASCII labels.
fn path_letters(text: const u8[:]) -> u32 {
    var mask: u32 = 0;
    for byte in text {
        if byte >= 128 { return 0xffffffff; }
        mask |= (1 as u32) << (byte & 31);
    }
    return mask;
}

fn add_path(entry: const u8[:], mode: u16) {
    listing.names.append(entry);
    listing.options.push(PathOption { end: listing.names.len as u32, letters: path_letters(entry), mode: mode, .. });
    var label: u8[>..] = [];
    if entry.len > listing.columns[0] { write_label(label, entry); }
    measure_local(label, path_kind(mode), listing.columns);
}

fn receive_paths() -> bool {
    path_work::receive() { entry, mode => add_path(entry, mode) }
}

// Path::parent in Rust skips a final dot. Helix therefore lists the
// directory above for it. The root has none.
fn above_dot(directory: u8[>..]&) -> bool {
    if directory == "/" { return false; }
    let above = path::parent(directory).len;
    directory.pop_n(directory.len - above);
    true
}

fn cache_paths(cursor: i64, enabled: bool, asynchronous: bool) {
    path_work::cancel();
    path_filters.clear();
    path_hits.clear();
    listing.options.clear();
    listing.names.clear();
    listing.directory.clear();
    listing.source.clear();
    listing.columns = [0;2];
    listing.count = 0;
    listing.start = -1;
    if !enabled { return; }
    var file: u8[>..] = [];
    listing.start = path_at_cursor(cursor, listing.source, file);
    if listing.start < 0 { return; }
    listing.directory.append(listing.source);
    let dot = listing.start < cursor && (file.len == 0 || file == ".");
    if dot && !above_dot(listing.directory) { return; }
    let capacity = unix::document_limit() / bytes_of([Ranked { 0, false, false, 1, 0, .. }]).len;
    if asynchronous && path_work::start(listing.directory, capacity) { return; }
    // Scripted input needs the entire result before the next key.
    let ok = path_work::collect(listing.directory, capacity) { entry, mode =>
        add_path(entry, mode);
        true
    };
    if ok { listing.count = listing.options.len; }
}

inline fn path_item(index: i64, cursor: i64) -> Item {
    let option = listing.options[index];
    let start = if index > 0 { listing.options[index-1].end as i64 } else { 0 };
    Item {
        kind: ItemKind.Completion, a: start, b: option.end, start: listing.start, end: cursor,
        row: 2, col: option.mode, index: cursor, completion_queue: PATH_QUEUE, ..
    }
}

fn expand_path_variables(text: const u8[:], out: u8[>..]&) {
    path::expand_variables(text, out);
}

// Return the byte gap in the original spelling, including percent-encoded
// characters. Directory comparison uses decoded, expanded, normalized paths.
fn path_at_cursor(cursor: i64, folder: u8[>..]&, filename: u8[>..]&) -> i64 {
    let source = completion::path_prefix(snapshot_through(cursor), cursor);
    if source.len == 0 { return -1; }
    var raw: u8[>..] = [];
    if starts_with(source, "file://") {
        if !uri::to_file_path(source, raw) { return -1; }
    } else { path::expand_tilde(source, raw); }
    var expanded: u8[>..] = [];
    expand_path_variables(raw, expanded);
    if expanded.len == 0 { return -1; }
    let size = completion::source_filename_len(source);
    if size != 0 { filename.append(path::basename(expanded)); }
    let dir = expanded[..expanded.len - filename.len];
    var full: u8[>..] = [];
    path::join(if buffer.path.len > 0 { path::parent(buffer.path) } else { buffer.cwd[..] }, dir, full);
    if !path::canonicalize(full, folder) { return -1; }
    cursor - size
}

fn path_ranges(cursor: i64, target: hx::Range, out: hx::Range[>..]&) {
    out.push(target);
    var parent: u8[>..] = [];
    var file: u8[>..] = [];
    if path_at_cursor(cursor, parent, file) < 0 { return; }
    var previous = -1;
    var candidate: u8[>..] = [];
    for r, i in buffer.ranges {
        if i == buffer.primary { continue; }
        let pos = hx::cursor(snapshot_text(), r);
        file.clear();
        candidate.clear();
        let start = path_at_cursor(pos, candidate, file);
        if start <= previous || candidate != parent || (start <= target.head && target.anchor <= pos) { continue; }
        out.push(hx::range(start, pos));
        previous = pos;
    }
    sort(out) { a, b => a.anchor < b.anchor };
}

fn path_kind(mode: i64) -> const u8[:] {
    let t = mode & 0xf000;
    if t == 0xa000 { return "link"; }
    if t == 0x4000 { return "folder"; }
    if t == 0x6000 { return "block"; }
    if t == 0xc000 { return "socket"; }
    if t == 0x2000 { return "char_device"; }
    if t == 0x1000 { return "fifo"; }
    "file"
}

fn path_documentation(item: Item, label: const u8[:], out: u8[>..]&) -> bool {
    var full: u8[>..] = [];
    var home: u8[>..] = [];
    path::join(listing.directory, label, full);
    format(out, "type: \x60", path_kind(item.col), "\x60\npermissions: \x60[");
    let masks = "rwxrwxrwx";
    for ch, i in masks {
        if (item.col & (256 >> i)) != 0 { out.push(ch); }
        else { out.push('-'); }
    }
    out.append("]\x60\nfull path: \x60");
    out.append(path::fold_home_dir(full, home));
    out.push('\x60');
    true
}
