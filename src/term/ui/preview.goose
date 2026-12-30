// Port of helix-term/src/ui/picker.rs PreviewCache. The caller bypasses the
// cache for open documents, whose unsaved text always takes precedence.
namespace pick;
import os;
import slice_pool;
import stdx.path;
import stdx.fs;
import view.encoding;
import core.chars;
import loader.walk;
import loader.ignore;
import term.settings;

const PREVIEW_FILE = -1;
const PREVIEW_DIRECTORY = -2;
const PREVIEW_PLACEHOLDER = -3;
const MAX_FILE_SIZE_FOR_PREVIEW = 10485760;
const PREVIEW_PREFIX = 65536;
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
    used: i64 = 0,
    partial: bool = false,
    options: walk::Options = walk::Options {},
}

var previews: PreviewEntry[>..] = [];
var preview_bytes = slice_pool<u8> {};
var preview_total: i64 = 0;
var preview_clock: i64 = 0;

fn discard(index: i64) {
    let entry .= previews[index];
    if entry.start < entry.end {
        free_slice(preview_bytes,preview_bytes.items[entry.start..entry.end]);
        preview_total -= entry.end - entry.start;
    }
    entry.used = 0;
    entry.path.clear();
    entry.start = 0;
    entry.end = 0;
}

fn oldest_entry() -> i64 {
    var oldest = -1;
    for &entry,i in previews {
        if entry.used != 0 && (oldest < 0 || entry.used < previews[oldest].used) { oldest = i; }
    }
    oldest
}

fn remember(file: const u8[:], meta: path::Metadata, kind: i64, data: const u8[:], partial: bool,
            options: walk::Options) {
    if data.len > MAX_CACHED_PREVIEW_BYTES || file.len > 4096 { return; }
    while preview_total + data.len > MAX_CACHED_PREVIEW_BYTES {
        let oldest = oldest_entry();
        if oldest < 0 { break; }
        discard(oldest);
    }
    var slot = -1;
    for &entry,i in previews { if entry.used == 0 { slot = i; break; } }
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
    entry.used = preview_clock;
    if data.len > 0 {
        let span = alloc_copy(preview_bytes,data);
        entry.start = preview_bytes.items.range_index(span);
        entry.end = entry.start + span.len;
        preview_total += span.len;
    }
}

// ui/picker/handlers.rs::directory_preview. The explorer owns ordering,
// ignore rules, virtual ../ and flattening single-child directories.
fn directory_preview(dir: const u8[:], out: u8[>..]&, options: walk::Options) -> bool {
    var entries: u8[>..] = [];
    var err: u8[>..] = [];
    if !walk::enumerate(dir,options,entries,err) { return false; }
    directory_rows(entries,out);
    true
}

fn directory_rows(entries: const u8[:], out: u8[>..]&) {
    var n = 0;
    var start = 0;
    while start < entries.len {
        var end = start;
        while end < entries.len && entries[end] != '\n' { end += 1; }
        let reserve = if end < entries.len { 1+TRUNCATED_DIRECTORY_PREVIEW.len } else { 0 };
        if (n+1 >= MAX_DIRECTORY_PREVIEW_ROWS && end < entries.len) ||
           out.len+end-start+reserve > MAX_DIRECTORY_PREVIEW_BYTES {
            out.append(TRUNCATED_DIRECTORY_PREVIEW);
            break;
        }
        out.append(entries[start..end]);
        if end < entries.len { out.push('\n'); }
        start = end+1;
        n += 1;
    }
}

// helix-term/src/lib.rs::is_binary. UTF-16 and UTF-32 contain valid
// embedded zero bytes. Check BOMs before looking at the first kilobyte.
fn is_binary(data: const u8[:]) -> bool {
    if starts_with(data,"\xef\xbb\xbf") || starts_with(data,"\x00\x00\xfe\xff") ||
       starts_with(data,"\xff\xfe") || starts_with(data,"\xfe\xff") { return false; }
    find(data[..min(1024,data.len)],"\0") >= 0 ||
        starts_with(data,"%PDF") || starts_with(data,"\x89PNG")
}

fn preview_text(data: const u8[:], out: u8[>..]&) -> bool {
    if is_binary(data) { return false; }
    var name: u8[>..] = [];
    var bom = false;
    return encoding::decode(data,"",out,name,bom);
}

// Untargeted previews only render the top of a file. Avoid decoding and
// copying several megabytes for every move through a list of large files.
fn copy_preview(text: const u8[:], out: u8[>..]&, line: i64) {
    out.clear();
    if line < 0 && text.len > PREVIEW_PREFIX {
        out.append(text[..hx::floor_char(text,PREVIEW_PREFIX)]);
    } else { out.append(text); }
}

fn prefix_end(data: const u8[:]) -> i64 {
    if data.len <= PREVIEW_PREFIX { return data.len; }
    if starts_with(data,"\xff\xfe\0\0") || starts_with(data,"\0\0\xfe\xff") { return PREVIEW_PREFIX; }
    let le = starts_with(data,"\xff\xfe");
    if le || starts_with(data,"\xfe\xff") {
        let high = data[PREVIEW_PREFIX - (if le { 1 } else { 2 })];
        if high >= 0xd8 && high <= 0xdb { return PREVIEW_PREFIX-2; }
        return PREVIEW_PREFIX;
    }
    hx::floor_char(data,PREVIEW_PREFIX)
}

fn read_preview(file: const u8[:], meta: path::Metadata, out: u8[>..]&, partial: bool,
                options: walk::Options) -> i64 {
    if (meta.mode & 0xf000) == 0x4000 {
        if directory_preview(file,out,options) { return PREVIEW_DIRECTORY; }
        out.append("<Invalid directory location>");
    } else if path::regular(meta) && meta.size > MAX_FILE_SIZE_FOR_PREVIEW {
        out.append("<File too large to preview>");
    } else {
        var data: u8[>..] = [];
        let limit = if partial { PREVIEW_PREFIX+4 } else { MAX_FILE_SIZE_FOR_PREVIEW };
        if !path::regular(meta) || !disk::prefix(file,limit,data) {
            out.clear();
            out.append("<File not found>");
        } else if preview_text(data[..if partial { prefix_end(data) } else { data.len }],out) { return PREVIEW_FILE; }
        else { out.clear(); out.append("<Binary file>"); }
    }
    PREVIEW_PLACEHOLDER
}

fn load_preview(file: const u8[:], out: u8[>..]&, line: i64 = 0) -> i64 {
    cached_preview(file,out,line,walk::Options { depth: 1, explorer: true, flatten: true, .. })
}

fn load_preview(file: const u8[:], out: u8[>..]&, line: i64, cfg: const editor::Config&) -> i64 {
    cached_preview(file,out,line,walk::options(cfg,true))
}

fn cached_preview(file: const u8[:], out: u8[>..]&, line: i64, options: walk::Options) -> i64 {
    out.clear();
    let meta = path::metadata(file);
    let partial = line < 0 && meta.size > PREVIEW_PREFIX && meta.size <= MAX_FILE_SIZE_FOR_PREVIEW &&
                   path::regular(meta);
    preview_clock += 1;
    for &entry,i in previews {
        if entry.used == 0 || entry.path != file { continue; }
        if !disk::same(entry.meta,meta) || (entry.partial && !partial) ||
           (entry.kind == PREVIEW_DIRECTORY && entry.options != options) { discard(i); break; }
        entry.used = preview_clock;
        if entry.end > entry.start {
            let data = preview_bytes.items[entry.start..entry.end];
            if entry.kind == PREVIEW_FILE { copy_preview(data,out,line); }
            else { out.append(data); }
        }
        return entry.kind;
    }
    let kind = read_preview(file,meta,out,partial,options);
    if meta.exists { remember(file,meta,kind,out,partial,options); }
    return kind;
}
