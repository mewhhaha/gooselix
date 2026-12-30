// helix-term/src/handlers/completion/path.rs. A path completion targets
// filename prefixes in the same directory as the primary cursor only.
namespace svc;

import stdx.remove;
import core.chars;
import stdx.path;
import stdx.env;
import core.completion;
import lsp.lib;
import lsp.state;
import lsp.result;

// PathEditContext shares a directory snapshot across all results. Keep
// read_dir order for ties. A filename can contain any byte except slash
// and NUL, but the upstream provider only admits valid UTF-8 strings.
struct PathOption {
    end: u32, mode: u16, matched: bool = true,
}

const PATH_QUEUE: i64 = -2;
var path_options: PathOption[>..] = [];
var path_names: u8[>..] = [];
var path_directory: u8[>..] = [];
var path_start: i64 = -1;

fn cache_paths(cursor: i64, enabled: bool) {
    path_options.clear();
    path_names.clear();
    path_directory.clear();
    path_start = -1;
    if !enabled { return; }
    var file: u8[>..] = [];
    path_start = path_at_cursor(cursor, path_directory, file);
    if path_start < 0 { return; }
    var target: u8[>..] = [];
    if !path::resolve_target(path_directory, target) { return; }
    let limit = unix::document_limit();
    let capacity = limit / bytes_of([Ranked { 0, false, false, 1, 0, .. }]).len;
    fn offer(fd: i64, entry: const u8[:]) -> bool {
        if !hx::valid_utf8(entry) { return true; }
        if path_names.len + entry.len > limit || path_options.len >= capacity { return false; }
        // Like DirEntry::metadata, inspect the link itself. Reading by
        // directory descriptor also covers entries beyond PATH_MAX.
        var data: u8[256] = [0;256];
        if unix::hx_stat_at(entry, data[..], fd, 256) == 0 {
            let mode = path::stat_fields(data).mode;
            path_names.append(entry);
            path_options.push(PathOption { path_names.len as u32, mode as u16, .. });
        }
        true
    }
    let _ = disk::every_entry_at(target, path::metadata(target)) { fd, entry, kind => offer(fd, entry) };
}

inline fn path_item(index: i64, cursor: i64) -> Item {
    let option = path_options[index];
    let start = if index > 0 { path_options[index-1].end as i64 } else { 0 };
    Item {
        kind: ItemKind.Completion, a: start, b: option.end, start: path_start, end: cursor,
        row: 2, col: option.mode, index: cursor, completion_queue: PATH_QUEUE, ..
    }
}

fn expand_path_variables(text: const u8[:], out: u8[>..]&) {
    path::expand_variables(text,out);
}

// Return the byte gap in the original spelling, including percent-encoded
// characters. Directory comparison uses decoded, expanded, normalized paths.
fn path_at_cursor(cursor: i64, folder: u8[>..]&, filename: u8[>..]&) -> i64 {
    let source = completion::path_prefix(snapshot_text(), cursor);
    if source.len == 0 { return -1; }
    var raw: u8[>..] = [];
    if starts_with(source, "file://") {
        if !lsp::decode_uri(source, raw) { return -1; }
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
    var dir: u8[>..] = [];
    var file: u8[>..] = [];
    if path_at_cursor(item.index, dir, file) < 0 { return false; }
    var full: u8[>..] = [];
    var home: u8[>..] = [];
    path::join(dir, label, full);
    format(out, "type: \x60", path_kind(item.col), "\x60\npermissions: \x60[");
    let masks = "rwxrwxrwx";
    for ch, i in masks {
        if (item.col & (256 >> i)) != 0 { out.push(ch); }
        else { out.push('-'); }
    }
    out.append("]\x60\nfull path: \x60");
    if env("HOME", home) && home.len > 0 && full.len > home.len && starts_with(full, home) && full[home.len] == '/' {
        out.push('~');
        out.append(full[home.len..]);
    } else { out.append(full); }
    out.push('\x60');
    true
}
