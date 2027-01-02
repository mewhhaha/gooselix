// Port of helix-term/src/ui/picker.rs PreviewCache. The caller bypasses the
// cache for open documents, whose unsaved text always takes precedence.
namespace pick;
import binary;
import os;
import slice_pool;
import stdx.path;
import stdx.fs;
import view.encoding;
import core.chars;
import loader.walk;
import loader.ignore;
import term.settings;
import term.ui.picker.handlers;
import core.syntax;
import core.syntax.languages;
import core.syntax.transport;
import platform.linux;

const PREVIEW_FILE = -1;
const PREVIEW_DIRECTORY = -2;
const PREVIEW_PLACEHOLDER = -3;
const PREVIEW_LOADING = -4;
const MAX_FILE_SIZE_FOR_PREVIEW = 10485760;
const PREVIEW_PREFIX = 65536;
let LOADING_PREVIEW: const u8[:] = "<Loading preview…>";
const MAX_CACHED_PREVIEWS = 32;
const MAX_CACHED_PREVIEW_BYTES = 33554432;
const MAX_DIRECTORY_PREVIEW_ROWS = 256;
const MAX_DIRECTORY_PREVIEW_BYTES = 2097152;
const TRUNCATED_DIRECTORY_PREVIEW = "… <directory preview truncated>";

struct PreviewEntry {
    path: u8[..4096] = "",
    meta: path::Metadata = path::Metadata {},
    kind: i64 = PREVIEW_FILE,
    start: i64 = 0,
    end: i64 = 0,
    mark_end: i64 = 0,
    syntax: PreviewSyntax = PreviewSyntax {},
    used: i64 = 0,
    serial: i64 = 0,
    partial: bool = false,
    options: walk::Options = walk::Options {},
}

var previews: PreviewEntry[>..] = [];
var preview_bytes = slice_pool<u8> {};
var preview_total: i64 = 0;
var preview_clock: i64 = 0;

fn discard(index: i64) {
    let entry .= previews[index];
    if active_preview == index { active_preview = -1; }
    if entry.start < entry.mark_end {
        free_slice(preview_bytes, preview_bytes.items[entry.start..entry.mark_end]);
        preview_total -= entry.mark_end - entry.start;
    }
    entry.used = 0;
    entry.path.clear();
    entry.start = 0;
    entry.end = 0;
    entry.mark_end = 0;
}

fn oldest_entry() -> i64 {
    var oldest = -1;
    for &entry, i in previews {
        if entry.used != 0 && (oldest < 0 || entry.used < previews[oldest].used) { oldest = i; }
    }
    oldest
}

fn remember(file: const u8[:], meta: path::Metadata, kind: i64, data: const u8[:], partial: bool,
            options: walk::Options, marks: i64 = 0, syntax: PreviewSyntax = PreviewSyntax {}) {
    if data.len > MAX_CACHED_PREVIEW_BYTES || file.len > 4096 { return; }
    while preview_total + data.len > MAX_CACHED_PREVIEW_BYTES {
        let oldest = oldest_entry();
        if oldest < 0 { break; }
        discard(oldest);
    }
    var slot = -1;
    for &entry, i in previews { if entry.used == 0 { slot = i; break; } }
    if slot < 0 {
        if previews.len == MAX_CACHED_PREVIEWS { slot = oldest_entry(); discard(slot); }
        else { slot = previews.len; previews.push(PreviewEntry {}); }
    }
    let entry .= previews[slot];
    entry.path.append(file);
    entry.meta = meta;
    entry.kind = kind;
    entry.partial = partial;
    entry.options = options;
    entry.syntax = syntax;
    entry.used = preview_clock;
    entry.serial = preview_clock;
    if data.len > 0 {
        let span = alloc_copy(preview_bytes, data);
        entry.start = preview_bytes.items.range_index(span);
        entry.mark_end = entry.start + span.len;
        entry.end = entry.mark_end - marks;
        preview_total += span.len;
    }
}

// ui/picker/handlers.rs::directory_preview. The explorer owns ordering,
// ignore rules, virtual ../ and flattening single-child directories.
// The row for the parent previews what the kernel finds above a link, and
// even the root has a row for its parent there.
fn directory_preview(dir: const u8[:], out: u8[>..]&, options: walk::Options) -> bool {
    var entries: u8[>..] = [];
    var above: u8[>..] = [];
    var err: u8[>..] = [];
    if ends_with(dir, "/../") && !path::physical(dir, above) { return false; }
    if above == "/" { walk::add(entries, "..", true); }
    if !walk::enumerate(if above.len > 0 { above[..] } else { dir }, options, entries, err) { return false; }
    directory_rows(entries, out, 0);
    true
}

// Control characters take no room in the listing.
fn drop_placeholders(out: u8[>..]&, from: i64) {
    var end = from;
    for i in from..out.len {
        if out[i] != 1 { out[end] = out[i]; end += 1; }
    }
    out.pop_n(out.len-end);
}

fn directory_rows(entries: const u8[:], out: u8[>..]&, separator: u8 = '\n') {
    var n = 0;
    var start = 0;
    while start < entries.len {
        var end = start;
        while end < entries.len && entries[end] != separator { end += 1; }
        let reserve = if end < entries.len { 1+TRUNCATED_DIRECTORY_PREVIEW.len } else { 0 };
        if (n+1 >= MAX_DIRECTORY_PREVIEW_ROWS && end < entries.len) ||
           out.len+end-start+reserve > MAX_DIRECTORY_PREVIEW_BYTES {
            out.append(TRUNCATED_DIRECTORY_PREVIEW);
            break;
        }
        let before = out.len;
        let _ = encoding::path_label(entries[start..end], out);
        drop_placeholders(out, before);
        if out.len+reserve > MAX_DIRECTORY_PREVIEW_BYTES {
            out.pop_n(out.len-before);
            out.append(TRUNCATED_DIRECTORY_PREVIEW);
            break;
        }
        if end < entries.len { out.push('\n'); }
        start = end+1;
        n += 1;
    }
}

// helix-term/src/lib.rs::is_binary. UTF-16 and UTF-32 contain valid
// embedded zero bytes. Check BOMs before looking at the first kilobyte.
fn is_binary(data: const u8[:]) -> bool {
    if starts_with(data, "\xef\xbb\xbf") || starts_with(data, "\x00\x00\xfe\xff") ||
       starts_with(data, "\xff\xfe") || starts_with(data, "\xfe\xff") { return false; }
    find(data[..min(1024, data.len)], "\0") >= 0 ||
        starts_with(data, "%PDF") || starts_with(data, "\x89PNG")
}

fn preview_text(data: const u8[:], out: u8[>..]&) -> bool {
    if is_binary(data) { return false; }
    var name: u8[>..] = [];
    var bom = false;
    return encoding::decode(data, "", out, name, bom);
}

// Untargeted previews only render the top of a file. Avoid decoding and
// copying several megabytes for every move through a list of large files.
fn copy_preview(text: const u8[:], out: u8[>..]&, line: i64) {
    out.clear();
    if line < 0 && text.len > PREVIEW_PREFIX {
        out.append(text[..hx::floor_char(text, PREVIEW_PREFIX)]);
    } else { out.append(text); }
}

fn prefix_end(data: const u8[:]) -> i64 {
    if data.len <= PREVIEW_PREFIX { return data.len; }
    if starts_with(data, "\xff\xfe\0\0") || starts_with(data, "\0\0\xfe\xff") { return PREVIEW_PREFIX; }
    let le = starts_with(data, "\xff\xfe");
    if le || starts_with(data, "\xfe\xff") {
        let high = data[PREVIEW_PREFIX - (if le { 1 } else { 2 })];
        if high >= 0xd8 && high <= 0xdb { return PREVIEW_PREFIX-2; }
        return PREVIEW_PREFIX;
    }
    hx::floor_char(data, PREVIEW_PREFIX)
}

fn read_preview(file: const u8[:], meta: path::Metadata, out: u8[>..]&, partial: bool,
                options: walk::Options) -> i64 {
    if (meta.mode & 0xf000) == 0x4000 {
        if directory_preview(file, out, options) { return PREVIEW_DIRECTORY; }
        out.append("<Invalid directory location>");
    } else if path::regular(meta) && meta.size > MAX_FILE_SIZE_FOR_PREVIEW {
        out.append("<File too large to preview>");
    } else {
        var data: u8[>..] = [];
        let limit = if partial { PREVIEW_PREFIX+4 } else { MAX_FILE_SIZE_FOR_PREVIEW };
        if !path::regular(meta) || !disk::prefix(file, limit, data) {
            out.clear();
            out.append("<File not found>");
        } else if preview_text(data[..if partial { prefix_end(data) } else { data.len }], out) { return PREVIEW_FILE; }
        else { out.clear(); out.append("<Binary file>"); }
    }
    PREVIEW_PLACEHOLDER
}

fn load_preview(file: const u8[:], out: u8[>..]&, line: i64 = 0) -> i64 {
    cached_preview(file, out, line, walk::Options { depth: 1, explorer: true, flatten: true, .. })
}

fn load_preview(file: const u8[:], out: u8[>..]&, line: i64, cfg: const editor::Config&) -> i64 {
    cached_preview(file, out, line, cfg.explorer)
}

// Disk previews are debounced and loaded off the editor loop. A cache
// hit is immediate. A new selection invalidates the previous worker, so
// late responses can neither populate its replacement nor trigger a draw.
fn request_preview(file: const u8[:], out: u8[>..]&, line: i64, cfg: const editor::Config&) -> i64 {
    out.clear();
    active_preview = -1;
    if !preview_job.enabled || file.len == 0 || file.len > 4096 || line > 4294967294 {
        cancel_preview();
        return load_preview(file, out, line, cfg);
    }
    // The worker has no access to the editor's trusted profile overrides.
    // Resolve the effective palette switch before consulting the cache.
    let id = syntax::detect(file, "");
    let setting = if id < 0 { -1 } else { syntax::language(id).rainbow_brackets };
    let rainbow = if setting < 0 { cfg.view.rainbow_brackets } else { setting == 1 };
    var request = PreviewRequest { line: line, language: id, options: cfg.explorer,
                                   syntax: cfg.view.syntax, rainbow: rainbow, generation: ts::generation, .. };
    request.file.append(file);
    if (preview_job.due >= 0 || (preview_job.child > 0 && !preview_job.cancelled)) &&
       preview_job.request == request { return first_preview(request, out); }
    cancel_preview();
    preview_clock += 1;
    for &entry, i in previews {
        if entry.used == 0 || entry.path != file { continue; }
        let query = entry.syntax;
        if !disk::same(entry.meta, path::metadata(file)) ||
           (entry.kind == PREVIEW_DIRECTORY && entry.options != request.options) ||
           (entry.kind == PREVIEW_FILE && (query.generation != ts::generation || query.enabled != request.syntax ||
            query.rainbow != request.rainbow || (entry.partial && line >= 0) ||
            (query.parsed && (max(0, line) < query.from_line || line > query.through_line)))) {
            discard(i);
            break;
        }
        active_preview = i;
        entry.used = preview_clock;
        if entry.start < entry.end {
            let data = preview_bytes.items[entry.start..entry.end];
            if entry.kind == PREVIEW_FILE { copy_preview(data, out, line); }
            else { out.append(data); }
        }
        return entry.kind;
    }
    preview_job.request = request;
    let kind = first_preview(request, out);
    if kind == PREVIEW_LOADING || (kind == PREVIEW_FILE && request.syntax && syntax::detect(file, out) >= 0) {
        preview_job.due = clock_ns()+PREVIEW_DELAY;
    } else {
        let syntax = PreviewSyntax { generation: request.generation, enabled: request.syntax, rainbow: request.rainbow, .. };
        remember(file, path::metadata(file), kind, out, false, request.options, 0, syntax);
    }
    kind
}

// A small file is there at once. The worker adds the colors of its grammar.
// Everything else waits for the worker.
fn first_preview(request: const PreviewRequest&, out: u8[>..]&) -> i64 {
    const SMALL = 32768;
    let meta = path::metadata(request.file);
    if path::regular(meta) && meta.size <= SMALL { return read_preview(request.file, meta, out, false, request.options); }
    out.append(LOADING_PREVIEW);
    PREVIEW_LOADING
}

fn preview_tick() -> bool {
    if preview_job.child <= 0 {
        if preview_job.due < 0 || clock_ns() < preview_job.due { return false; }
        if start_preview() { return false; }
    } else {
        let status = poll_preview();
        if status == 0 { return false; }
        if preview_job.cancelled {
            terminate_preview();
            preview_job.reply.clear();
            return false;
        }
        if status > 0 && accept_preview(preview_job.request, preview_job.reply) {
            preview_job.reply.clear();
            return true;
        }
    }
    // A runtime that cannot re-enter its executable still has working
    // synchronous previews. Avoid a frame-by-frame restart loop.
    cancel_preview(true);
    preview_job.enabled = false;
    true
}

fn accept_preview(request: const PreviewRequest&, packet: const u8[:]) -> bool {
    if packet.len < PREVIEW_HEADER || packet[..4] != "GPR1" { return false; }
    let kind = -(packet[4] as i64);
    if kind < PREVIEW_PLACEHOLDER || kind > PREVIEW_FILE { return false; }
    let size: i64 = binary::u32le(packet, 8);
    let extra = packet.len-PREVIEW_HEADER-size;
    if extra < 0 || extra > PREVIEW_MARK_LIMIT || packet.len > MAX_PREVIEW_REPLY { return false; }
    let info = PreviewSyntax { generation: request.generation, enabled: request.syntax, rainbow: request.rainbow,
        parsed: packet[6] != 0, first: binary::u32le(packet, 12), past: binary::u32le(packet, 16),
        from_line: binary::u32le(packet, 20), through_line: binary::u32le(packet, 24) };
    let meta = path::Metadata { exists: packet[7] != 0, mode: binary::u32le(packet, 28),
        inode: binary::u64le(packet, 32) as! i64, device: binary::u64le(packet, 40) as! i64,
        size: binary::u64le(packet, 48) as! i64, mtime: binary::u64le(packet, 56) as! i64, .. };
    preview_clock += 1;
    remember(request.file, meta, kind, packet[PREVIEW_HEADER..], packet[5] != 0, request.options, extra, info);
    true
}

fn prepared_preview(file: const u8[:], text: const u8[:]) -> i64 {
    if active_preview < 0 || active_preview >= previews.len { return -1; }
    let entry .= previews[active_preview];
    if entry.kind != PREVIEW_FILE || entry.syntax.generation != ts::generation ||
       path::basename(file) != path::basename(entry.path) || text.len > entry.end-entry.start ||
       text != preview_bytes.items[entry.start..entry.start+text.len] { return -1; }
    active_preview
}

fn preview_worker() -> i32 {
    var request = PreviewRequest {};
    var name: u8[>..] = [];
    if !worker_input(request, name) { return 1; }
    ts::cancel_fd = 0;
    ts::interactive = false;
    if ts::cancelled() { return 0; }
    let meta = path::metadata(request.file);
    let prefix = request.line < 0 && path::regular(meta) && meta.size > PREVIEW_PREFIX;
    var text: u8[>..] = [];
    let kind = read_preview(request.file, meta, text, prefix && !request.syntax, request.options);
    var marks: u8[>..] = [];
    var info = PreviewSyntax {};
    if request.syntax && kind == PREVIEW_FILE && text.len > 0 && !ts::cancelled() {
        info = worker_highlights(request, text, name, marks);
        ts::shutdown();
    }
    if ts::cancelled() { return 0; }
    let partial = kind == PREVIEW_FILE && request.line < 0 && (prefix || text.len > PREVIEW_PREFIX);
    let size = if partial { hx::floor_char(text, min(text.len, PREVIEW_PREFIX)) } else { text.len };
    if size+marks.len > MAX_CACHED_PREVIEW_BYTES { return 1; }
    var header: u8[>..] = [];
    header.append("GPR1");
    header.push((-kind) as u8);
    header.push(if partial { 1 } else { 0 });
    header.push(if info.parsed { 1 } else { 0 });
    header.push(if meta.exists { 1 } else { 0 });
    for value in [size, info.first, info.past, info.from_line, info.through_line, meta.mode] {
        preview_uint(header, value);
    }
    for value in [meta.inode, meta.device, meta.size, meta.mtime] { preview_uint(header, value, 8); }
    if !unix::write_all(1, header) || !unix::write_all(1, text[..size]) || !unix::write_all(1, marks) { return 1; }
    0
}

fn cached_preview(file: const u8[:], out: u8[>..]&, line: i64, options: walk::Options) -> i64 {
    out.clear();
    let meta = path::metadata(file);
    let partial = line < 0 && meta.size > PREVIEW_PREFIX && meta.size <= MAX_FILE_SIZE_FOR_PREVIEW &&
                   path::regular(meta);
    preview_clock += 1;
    for &entry, i in previews {
        if entry.used == 0 || entry.path != file { continue; }
        if !disk::same(entry.meta, meta) || (entry.partial && !partial) ||
           (entry.kind == PREVIEW_DIRECTORY && entry.options != options) { discard(i); break; }
        entry.used = preview_clock;
        if entry.end > entry.start {
            let data = preview_bytes.items[entry.start..entry.end];
            if entry.kind == PREVIEW_FILE { copy_preview(data, out, line); }
            else { out.append(data); }
        }
        return entry.kind;
    }
    let kind = read_preview(file, meta, out, partial, options);
    if meta.exists { remember(file, meta, kind, out, partial, options); }
    return kind;
}
