// helix-term/src/application/diagnostic_batch.rs. Each transport is
// dedicated to one server. Mark superseded frames in the ready input,
// keeping all original bytes available for a blocking command to replay.
namespace diagnostic_batch;

import lsp.protocol;
import lsp_types.lib;
import stdx.uri;
import platform.linux;

struct Batch { remaining: i64 = 0, skip: u64 = 0 }
struct Key { first: i64, past: i64, version: i64 }

fn discarded(batch: Batch) -> bool { (batch.skip & 1) != 0 }

fn consumed(batch: Batch&) {
    if batch.remaining > 0 {
        batch.remaining--;
        batch.skip >>= 1;
    }
}

fn signed(n: json::WireNode?) -> bool {
    let v, ok = json::as_i64(n);
    ok && v >= -2147483648 && v <= 2147483647
}

fn text(n: json::WireNode?) -> bool {
    let _, ok = json::as_string(n);
    ok
}

fn position(n: json::WireNode?) -> bool {
    let row, line = json::as_i64(json::member(n, "line"));
    let col, character = json::as_i64(json::member(n, "character"));
    line && character && row >= 0 && col >= 0 && row <= 4294967295 && col <= 4294967295
}

fn range(n: json::WireNode?) -> bool {
    position(json::member(n, "start")) && position(json::member(n, "end"))
}

// A malformed replacement must never discard the report before it.
// Opaque diagnostic data has no shape restrictions.
fn valid_fields(item: json::WireNode?) -> bool {
    if !range(json::member(item, "range")) || !text(json::member(item, "message")) { return false; }
    let level .= json::member(item, "severity");
    if rpc::nonnull(level) && !signed(level) { return false; }
    let source .= json::member(item, "source");
    if rpc::nonnull(source) && !text(source) { return false; }
    let code .= json::member(item, "code");
    if rpc::nonnull(code) && !text(code) && !signed(code) { return false; }
    let description .= json::member(item, "codeDescription");
    if rpc::nonnull(description) && uri::scheme(rpc::string(description, "href")).len == 0 { return false; }
    let tags .= json::member(item, "tags");
    if rpc::nonnull(tags) && !rpc::array(tags) { return false; }
    let related .= json::member(item, "relatedInformation");
    !rpc::nonnull(related) || rpc::array(related)
}

fn valid_note(note: json::WireNode?) -> bool {
    let location .= json::member(note, "location");
    text(json::member(note, "message")) && range(json::member(location, "range")) &&
    uri::scheme(rpc::string(location, "uri")).len > 0
}

fn valid(item: json::WireNode?) -> bool {
    if !valid_fields(item) { return false; }
    var tag .= rpc::first(json::member(item, "tags"));
    while tag {
        if !signed(tag) { return false; }
        tag .= tag.next;
    }
    var note .= rpc::first(json::member(item, "relatedInformation"));
    while note {
        if !valid_note(note) { return false; }
        note .= note.next;
    }
    true
}

fn valid_items(list: json::WireNode?) -> bool {
    if !rpc::array(list) { return false; }
    var item .= rpc::first(list);
    while item {
        if !valid(item) { return false; }
        item .= item.next;
    }
    true
}

// Absence and null are equivalent, distinct from every signed i32.
const UNVERSIONED: i64 = 2147483648;

fn version(params: json::WireNode?) -> i64, bool {
    let value .= json::member(params, "version");
    if !rpc::nonnull(value) { return UNVERSIONED, true; }
    return rpc::number(value), signed(value);
}

fn include(batch: Batch&, keys: Key[..64]&, names: u8[>..]&, root: json::WireNode?) -> bool {
    if rpc::classify(root) != rpc::Kind.Notification ||
       rpc::string(root, "method") != lsp::wire_name(lsp::Notification.PublishDiagnostics) { return false; }
    let params .= json::member(root, "params");
    let file = rpc::string(params, "uri");
    let revision, ok = version(params);
    let list .= json::member(params, "diagnostics");
    if file.len > 65536 || uri::scheme(file).len == 0 || !rpc::array(list) || !ok {
        return false;
    }
    // The head is already being dispatched. Check each potential
    // replacement before suppressing any earlier publication.
    if keys.len > 0 && !valid_items(list) { return false; }
    for i in keys.len {
        let j = keys.len - 1 - i;
        let key = keys[j];
        if key.version == revision && names[key.first..key.past] == file {
            batch.skip |= (1 as u64) << j;
            break;
        }
    }
    keys.push(Key { names.len, names.len + file.len, revision });
    names.append(file);
    batch.remaining++;
    true
}

// Read only complete packets already buffered behind the head. As in
// the application, cap a ready batch at 64 messages. The leading frame
// can be large and uses the incremental decoder. Bound the lookahead to
// 64 KiB so a following large response can yield on its own turn.
fn coalesce(batch: Batch&, head: json::WireNode?, tail: const u8[:]) {
    if batch.remaining > 0 || tail.len == 0 { return; }
    var keys: Key[..64] = [];
    var names: u8[>..] = [];
    if !include(batch, keys, names, head) { return; }
    let input = tail[..min(tail.len, 65536)];
    var pos = 0;
    while pos < input.len && keys.len < keys.cap {
        let at, len = rpc::read_frame(input[pos..]);
        if at <= 0 { break; }
        let payload = input[pos + at..pos + at + len];
        if !rpc::fits_nodes(payload, unix::document_limit() / 64) { break; }
        var nodes: json::WireNode[>..] = [];
        var decoded: u8[>..] = [];
        let root, err = json::parse(payload, nodes, decoded);
        if err.len > 0 || !include(batch, keys, names, root) { break; }
        pos += at + len;
    }
}
