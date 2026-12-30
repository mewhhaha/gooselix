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

root struct Watchers {
    watchers: Watcher[>..] = [],
    bytes: u8[>..] = [],
}

fn unregister(w: Watchers&, id: const u8[:]) {
    var n = 0;
    var at = 0;
    for watcher in w.watchers {
        if watcher.id == id { continue; }
        var copy = watcher;
        let delta = watcher.base - at;
        copy.base -= delta;
        copy.pattern -= delta;
        copy.end -= delta;
        w.watchers[n] = copy;
        for i in watcher.base..watcher.end { w.bytes[at] = w.bytes[i]; at++; }
        n++;
    }
    w.watchers.pop_n(w.watchers.len - n);
    w.bytes.resize(at, 0);
}

fn register(w: Watchers&, id: const u8[:], options: json::Node?) {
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
        if glob.len > 0 && (!relative || decode_uri(base, w.bytes)) {
            let at = w.bytes.len;
            w.bytes.append(glob);
            var entry = Watcher { kind: rpc::integer(watch, "kind", 7), base: p, pattern: at, end: w.bytes.len, .. };
            entry.id.append(id);
            w.watchers.push(entry);
        }
        watch .= watch.next;
    }
}

fn watched(w: const Watchers&, file: const u8[:], typ: i64) -> bool {
    if typ < 1 || typ > 3 { return false; }
    for watcher in w.watchers {
        if (watcher.kind & (1 << (typ - 1))) == 0 { continue; }
        let base = w.bytes[watcher.base..watcher.pattern];
        let pattern = w.bytes[watcher.pattern..watcher.end];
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
    var parsed: json::Node[>..] = [];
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
