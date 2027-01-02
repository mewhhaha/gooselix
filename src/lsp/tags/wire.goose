// Child-to-editor protocol for syntax_workspace_symbol_picker. A token
// scopes each packet to one query. Rows can cross packet boundaries, so
// definitions and names need not fit in the socket's packet size.
namespace svc;

import binary;
import lsp.tags.query;
import platform.linux;

struct TagRow {
    kind: i64, name: SavedSpan, path: SavedSpan, start: i64, end: i64, row: i64, last_row: i64,
}

root struct TagScan {
    running: bool = false,
    workspace: u8[>..] = [],
    rows: TagRow[>..] = [],
    data: u8[>..] = [],
    files: u8[>..] = [],
    document: i64 = -1,
    pos: i64 = 0, done: bool = false,
    publish_at: i64 = 0, published: i64 = -1, truncated: bool = false,
}

root struct TagChannel {
    pid: i64 = -1, fd: i64 = -1,
    token: i64 = 0, worker: bool = false,
    packet: u8[>..] = [],
    partial: u8[>..] = [],
}

var scan = TagScan {};
var tag_channel = TagChannel {};
let TAG_PACKET: i64 = 32768;

fn keep_tag_bytes(text: const u8[:]) -> SavedSpan {
    let a = scan.data.len;
    scan.data.append(text);
    SavedSpan { a, scan.data.len }
}

fn save_tag(file: const u8[:], name: const u8[:], tag: IndexedTag) -> bool {
    let max = unix::document_limit();
    if scan.rows.len >= max / 128 || file.len + name.len > max - scan.data.len {
        scan.truncated = true;
        return false;
    }
    let label = keep_tag_bytes(name);
    let path = keep_tag_bytes(file);
    scan.rows.push(TagRow { tag.tag.kind, label, path, tag.tag.start, tag.tag.end, tag.row, tag.last_row });
    true
}

fn start_tag_packet(kind: u8) {
    tag_channel.packet.clear();
    ts::put_u32(tag_channel.packet, tag_channel.token);
    tag_channel.packet.push(kind);
}

// Observe both EOF and replacement queries even when the editor has not
// yet drained a full result socket.
fn flush_tag_packet() -> bool {
    while !ts::cancelled() {
        let n = unix::hx_send(tag_channel.packet, tag_channel.fd);
        if n == tag_channel.packet.len { start_tag_packet('R'); return true; }
        if n == -4 { continue; }
        if n != -11 { return false; }
        let ready = unix::hx_poll(tag_channel.fd, -1, 5, 50);
        if ready < 0 && ready != -4 { return false; }
    }
    false
}

fn tag_payload(data: const u8[:]) -> bool {
    var at = 0;
    while at < data.len {
        if tag_channel.packet.len == TAG_PACKET && !flush_tag_packet() { return false; }
        let size = min(data.len - at, TAG_PACKET - tag_channel.packet.len);
        tag_channel.packet.append(data[at..at + size]);
        at += size;
    }
    true
}

fn emit_tags(file: const u8[:], text: const u8[:], indexed: const IndexedTag[:], workspace: bool) -> bool {
    for entry, i in indexed {
        if i % 256 == 0 && ts::cancelled() { return false; }
        let t = entry.tag;
        if workspace && !tag_match(text, t.name, t.past) { continue; }
        let name = text[t.name..t.past];
        if !tag_channel.worker {
            if !save_tag(file, name, entry) { return false; }
            continue;
        }
        if tag_channel.packet.len + 25 > TAG_PACKET && !flush_tag_packet() { return false; }
        tag_channel.packet.push(t.kind as u8);
        for n in [t.start, t.end, entry.row, entry.last_row, file.len, name.len] {
            ts::put_u32(tag_channel.packet, n);
        }
        if !tag_payload(file) || !tag_payload(name) { return false; }
    }
    true
}

fn consume_tag_rows(data: const u8[:]) -> i64 {
    var at = 0;
    while at + 25 <= data.len {
        let file: i64 = binary::u32le(data, at + 17);
        let name: i64 = binary::u32le(data, at + 21);
        let end = at + 25 + file + name;
        if end > data.len { break; }
        let t = Tag { data[at], binary::u32le(data, at + 1), binary::u32le(data, at + 5), 0, 0 };
        let row = IndexedTag { t, binary::u32le(data, at + 9), binary::u32le(data, at + 13) };
        if t.kind >= TAG_KINDS.len || t.start > t.end || row.row > row.last_row ||
           !save_tag(data[at + 25..end - name], data[end - name..end], row) { return -1; }
        at = end;
    }
    at
}

fn receive_tag_rows(bytes: const u8[:]) -> bool {
    if tag_channel.partial.len == 0 {
        let used = consume_tag_rows(bytes);
        if used < 0 { return false; }
        tag_channel.partial.append(bytes[used..]);
        return true;
    }
    if bytes.len > unix::document_limit() - tag_channel.partial.len { scan.truncated = true; return false; }
    tag_channel.partial.append(bytes);
    let used = consume_tag_rows(tag_channel.partial);
    if used < 0 { return false; }
    if used > 0 {
        for i in tag_channel.partial.len - used { tag_channel.partial[i] = tag_channel.partial[i + used]; }
        tag_channel.partial.pop_n(used);
    }
    true
}
