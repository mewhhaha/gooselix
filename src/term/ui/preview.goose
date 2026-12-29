// Port of helix-term/src/ui/picker.rs PreviewCache. The caller bypasses the
// cache for open documents, whose unsaved text always takes precedence.
namespace pick;
import os;
import slice_pool;
import stdx.path;
import stdx.fs;
import view.encoding;
import core.chars;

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

fn remember(file: const u8[:], meta: path::Metadata, kind: i64, data: const u8[:], partial: bool) {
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
    entry.used = preview_clock;
    if data.len > 0 {
        let span = alloc_copy(preview_bytes,data);
        entry.start = preview_bytes.items.range_index(span);
        entry.end = entry.start + span.len;
        preview_total += span.len;
    }
}

fn directory_preview(dir: const u8[:], out: u8[>..]&) -> bool {
    var entries: u8[>..] = [];
    if !list_dir(dir,entries) { return false; }
    var n = 0;
    var file: u8[>..] = [];
    for entry in split(entries,'\n') {
        if entry.len == 0 { continue; }
        if n >= MAX_DIRECTORY_PREVIEW_ROWS ||
           out.len+entry.len+2+TRUNCATED_DIRECTORY_PREVIEW.len > MAX_DIRECTORY_PREVIEW_BYTES {
            out.append(TRUNCATED_DIRECTORY_PREVIEW);
            break;
        }
        file.clear();
        path::join(dir,entry,file);
        out.append(entry);
        if is_dir(file) { out.push('/'); }
        out.push('\n');
        n += 1;
    }
    true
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

fn read_preview(file: const u8[:], meta: path::Metadata, out: u8[>..]&, partial: bool) -> i64 {
    if (meta.mode & 0xf000) == 0x4000 {
        if directory_preview(file,out) { return PREVIEW_DIRECTORY; }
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
    out.clear();
    let meta = path::metadata(file);
    let partial = line < 0 && meta.size > PREVIEW_PREFIX && meta.size <= MAX_FILE_SIZE_FOR_PREVIEW &&
                   path::regular(meta);
    preview_clock += 1;
    for &entry,i in previews {
        if entry.used == 0 || entry.path != file { continue; }
        if !disk::same(entry.meta,meta) || (entry.partial && !partial) { discard(i); break; }
        entry.used = preview_clock;
        if entry.end > entry.start {
            let data = preview_bytes.items[entry.start..entry.end];
            if entry.kind == PREVIEW_FILE { copy_preview(data,out,line); }
            else { out.append(data); }
        }
        return entry.kind;
    }
    let kind = read_preview(file,meta,out,partial);
    if meta.exists { remember(file,meta,kind,out,partial); }
    return kind;
}
