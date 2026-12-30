// helix-lsp/src/file_event.rs
namespace lsp;

import lsp.file_operations;
import lsp.transport;
import stdx.path;

struct Watcher {
    id: u8[..256] = "",
    kind: i64 = 7,
    base: i64, pattern: i64, end: i64,
}

var watcher_pool = slice_pool<Watcher> {};

struct Watchers {
    watchers: svc_pool::Span = svc_pool::Span {},
    bytes: svc_pool::Span = svc_pool::Span {},
}

fn reset(w: Watchers&) {
    svc_pool::release(watcher_pool, w.watchers);
    svc_pool::clear(w.bytes);
}

fn unregister(w: Watchers&, id: const u8[:]) {
    var n = 0;
    var at = 0;
    for watcher in svc_pool::view(watcher_pool, w.watchers) {
        if watcher.id == id { continue; }
        var copy = watcher;
        let delta = watcher.base - at;
        copy.base -= delta;
        copy.pattern -= delta;
        copy.end -= delta;
        svc_pool::view(watcher_pool, w.watchers)[n] = copy;
        for i in watcher.base..watcher.end { svc_pool::bytes(w.bytes)[at] = svc_pool::bytes(w.bytes)[i]; at++; }
        n++;
    }
    svc_pool::resize(watcher_pool, w.watchers, n);
    svc_pool::resize(svc_pool::byte_pool, w.bytes, at);
}

fn register(w: Watchers&, id: const u8[:], options: json::WireNode?) {
    if id.len > 256 { return; }
    unregister(w, id);
    var watch .= rpc::first(json::member(options, "watchers"));
    while watch {
        let pattern .= json::member(watch, "globPattern");
        let relative = rpc::object(pattern);
        let glob = if relative { rpc::string(pattern, "pattern") } else { rpc::text(pattern) };
        let uri .= json::member(pattern, "baseUri");
        let base = if rpc::object(uri) { rpc::string(uri, "uri") } else { rpc::text(uri) };
        let p = w.bytes.len;
        var prefix: u8[>..] = [];
        if glob.len > 0 && (!relative || decode_uri(base, prefix)) {
            svc_pool::add(w.bytes, prefix);
            let at = w.bytes.len;
            svc_pool::add(w.bytes, glob);
            var entry = Watcher { kind: rpc::integer(watch, "kind", 7), base: p, pattern: at, end: w.bytes.len, .. };
            entry.id.append(id);
            svc_pool::push(watcher_pool, w.watchers, entry);
        }
        watch .= watch.next;
    }
}

fn watched(w: const Watchers&, file: const u8[:], typ: i64) -> bool {
    if typ < 1 || typ > 3 { return false; }
    for watcher in svc_pool::view(watcher_pool, w.watchers) {
        if (watcher.kind & (1 << (typ - 1))) == 0 { continue; }
        let base = svc_pool::bytes(w.bytes)[watcher.base..watcher.pattern];
        let pattern = svc_pool::bytes(w.bytes)[watcher.pattern..watcher.end];
        let relative = path::relative(file, base);
        if base.len > 0 && relative.len == file.len { continue; }
        if glob(pattern, relative, false, true) { return true; }
    }
    false
}

fn file_event(wire: rpc::Transport&, w: const Watchers&, file: const u8[:], typ: i64) {
    if !watched(w, file, typ) { return; }
    var uri: u8[>..] = [];
    encode_uri(file, uri);
    var params: u8[>..] = [];
    params.append("{\"changes\":[{\"uri\":");
    json::format_string(params, uri);
    format(params, ",\"type\":", typ, "}]}");
    let _ = rpc::notification(wire, lsp_notification::DidChangeWatchedFiles, params);
}

// Match a file operation against static per-server interests advertised at
// initialization. A post-rename callback matches the destination path.
fn file_operation(wire: rpc::Transport&, capabilities: const u8[:], key: const u8[:], method: const u8[:],
                  target: const u8[:], origin: const u8[:], directory: bool) {
    var params: u8[>..] = [];
    if operation_params(capabilities, key, target, origin, directory, params) {
        let _ = rpc::notification(wire, method, params);
    }
}

fn operation_params(capabilities: const u8[:], key: const u8[:], target: const u8[:],
                    origin: const u8[:], directory: bool, params: u8[>..]&) -> bool {
    var parsed: json::WireNode[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(capabilities, parsed, decoded);
    if err.len > 0 { return false; }
    let workspace .= json::member(root, "workspace");
    let operations .= json::member(workspace, "fileOperations");
    let match_path = if key == "willRename" { origin } else { target };
    if !has_interest(json::member(operations, key), match_path, directory) { return false; }
    var uri: u8[>..] = [];
    params.append("{\"files\":[{");
    if origin.len > 0 {
        params.append("\"oldUri\":");
        encode_uri(origin, uri);
        if directory && !ends_with(uri, "/") { uri.push('/'); }
        json::format_string(params, uri);
        params.append(",\"newUri\":");
        uri.clear();
    } else { params.append("\"uri\":"); }
    encode_uri(target, uri);
    if directory && !ends_with(uri, "/") { uri.push('/'); }
    json::format_string(params, uri);
    params.append("}]}");
    true
}
