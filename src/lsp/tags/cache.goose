// helix-term/src/commands/syntax.rs::SearchState. A picker keeps the
// decoded text and extracted definitions together across queries. A changed
// inode, timestamp or size invalidates the entry. Closing the picker drops
// the worker and all of its parse data.
namespace svc;

import lsp.tags.wire;
import stdx.fs;

struct TagFile {
    file: SavedSpan, text: SavedSpan, tags: SavedSpan, meta: path::Metadata,
    previous: i64,
}

root struct TagCache {
    buckets: u32[16384] = [0;16384],
    files: TagFile[>..] = [],
    names: u8[>..] = [],
    bytes: u8[>..] = [],
    tags: IndexedTag[>..] = [],
}

var tag_cache = TagCache {};

fn clear_tag_cache() {
    if tag_cache.files.len == 0 { return; }
    for &bucket in tag_cache.buckets { bucket = 0; }
    tag_cache.files.clear();
    tag_cache.names.clear();
    tag_cache.bytes.clear();
    tag_cache.tags.clear();
}

fn tag_bucket(file: const u8[:]) -> i64 {
    var hash_value: u64 = 0;
    for c in file { hash_value = hash_mix(hash_value ^ c); }
    return (hash_value & 16383) as i64;
}

fn cached_tag_file(file: const u8[:], meta: path::Metadata) -> i64 {
    let bucket = tag_bucket(file);
    var at = (tag_cache.buckets[bucket] as i64) - 1;
    while at >= 0 {
        let entry = tag_cache.files[at];
        if tag_cache.names[entry.file.a..entry.file.b] == file {
            if disk::same(entry.meta, meta) { return at; }
            return -1;
        }
        at = entry.previous;
    }
    -1
}

fn cache_tags(file: const u8[:], meta: path::Metadata, text: const u8[:], tags: const IndexedTag[:]) {
    let max_bytes = min(64 * 1024 * 1024, unix::document_limit() / 2);
    let max_tags = min(250000, unix::document_limit() / 128);
    let size = if tags.len == 0 { 0 } else { text.len };
    if size > max_bytes || tags.len > max_tags || file.len > max_bytes { return; }
    if tag_cache.files.len >= 8192 || file.len > max_bytes - tag_cache.names.len ||
       size > max_bytes - tag_cache.bytes.len || tags.len > max_tags - tag_cache.tags.len {
        clear_tag_cache();
    }
    let a = tag_cache.names.len;
    let b = tag_cache.bytes.len;
    let c = tag_cache.tags.len;
    tag_cache.names.append(file);
    tag_cache.bytes.append(text[..size]);
    tag_cache.tags.append(tags);
    let bucket = tag_bucket(file);
    tag_cache.files.push(TagFile {
        SavedSpan { a, tag_cache.names.len },
        SavedSpan { b, tag_cache.bytes.len },
        SavedSpan { c, tag_cache.tags.len },
        meta, (tag_cache.buckets[bucket] as i64) - 1,
    });
    tag_cache.buckets[bucket] = tag_cache.files.len as u32;
}

fn cached_file_matches(text: const u8[:]) -> bool {
    var decoder = hgrep::Decoder {};
    var state = hgrep::Scan {};
    while !ts::cancelled() {
        let rows = hgrep::view_rows(tag_file_pattern, tag_file_machine, decoder, text,
                                    state, false, clock_ns() + 4000000);
        if rows.first != -2 { return rows.first >= 0; }
    }
    false
}

// The disk matcher stops after its first hit. It shares global search's
// UTF-16 BOM handling, binary detection, smart-case parser and line buffer.
fn tag_file_matches(file: const u8[:]) -> bool {
    let fd = unix::hx_open(file, 0x800, 0);
    if fd < 0 { return false; }
    defer { let _ = unix::hx_close(fd); }
    var decoder = hgrep::Decoder {};
    var state = hgrep::Scan {};
    var text: u8[>..] = [];
    var chunk: u8[65536] = [0;65536];
    while !ts::cancelled() {
        let rows, read = hgrep::scan_block(tag_file_pattern, tag_file_machine, decoder, text,
                                           state, false, clock_ns() + 4000000);
        if rows.first >= 0 { return true; }
        if read {
            let n = unix::hx_read(chunk[..], fd);
            if n == -4 { continue; }
            let need = if decoder.encoding == hgrep::Input.Utf8 { n } else { n * 2 + 4 };
            if n < 0 || need > unix::document_limit() - text.len ||
               !hgrep::feed(decoder, chunk[..n], text, false, n == 0) { return false; }
        } else if rows.first != -2 { break; }
    }
    false
}

fn scan_tag_file(name: const u8[:]) -> bool {
    if name.len == 0 { return true; }
    var file: u8[>..] = [];
    path::join(scan.workspace, name, file);
    if file == buffer.path || document_index(file) >= 0 { return true; }
    let meta = path::metadata(file);
    if !path::regular(meta) || meta.size > unix::document_limit() { return true; }
    let found = cached_tag_file(file, meta);
    if found >= 0 {
        let row = tag_cache.files[found];
        if row.tags.a == row.tags.b { return true; }
        let text = tag_cache.bytes[row.text.a..row.text.b];
        if !cached_file_matches(text) { return true; }
        return emit_tags(file, text, tag_cache.tags[row.tags.a..row.tags.b], true);
    }
    if !tag_file_matches(file) { return true; }
    var text: u8[>..] = [];
    if !read_target(file, text) || ts::cancelled() { return true; }
    let id = syntax::detect(file, text);
    var indexed: IndexedTag[>..] = [];
    if id >= 0 {
        var language: u8[>..] = [];
        language.append(syntax::language_name(id));
        index_tags(text, language, indexed);
    }
    if ts::cancelled() { return false; }
    cache_tags(file, meta, text, indexed);
    emit_tags(file, text, indexed, true)
}

fn scan_tags(file: const u8[:], text: const u8[:], language: const u8[:], workspace: bool) -> bool {
    var indexed: IndexedTag[>..] = [];
    index_tags(text, language, indexed);
    emit_tags(file, text, indexed, workspace)
}
