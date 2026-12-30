// helix-lsp/src/file_event.rs
namespace lsp;

import lsp.file_operations;
import lsp.transport;

struct Watcher {
    // Only the first watcher of each registration stores its ID.
    // Later entries share it and move with it during compaction.
    id: i64 = -1,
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
    var keep = false;
    for watcher in svc_pool::view(watcher_pool, w.watchers) {
        let start = if watcher.id >= 0 { watcher.id } else { watcher.base };
        if watcher.id >= 0 { keep = svc_pool::bytes(w.bytes)[start..watcher.base] != id; }
        if !keep { continue; }
        var copy = watcher;
        let delta = start - at;
        if copy.id >= 0 { copy.id -= delta; }
        copy.base -= delta;
        copy.pattern -= delta;
        copy.end -= delta;
        svc_pool::view(watcher_pool, w.watchers)[n] = copy;
        if delta > 0 {
            for i in start..watcher.end { svc_pool::bytes(w.bytes)[at] = svc_pool::bytes(w.bytes)[i]; at++; }
        } else { at = watcher.end; }
        n++;
    }
    svc_pool::resize(watcher_pool, w.watchers, n);
    svc_pool::resize(svc_pool::byte_pool, w.bytes, at);
}

// Serde accepts a record as a map or as a sequence of its fields.
fn watch_pair(node: json::WireNode?, left: const u8[:], right: const u8[:]) -> json::WireNode?, json::WireNode? {
    if rpc::array(node) {
        if rpc::nth(node,1) == null || rpc::nth(node,2) != null { return null,null; }
        return rpc::first(node),rpc::nth(node,1);
    }
    return json::member(node,left),json::member(node,right);
}

struct WatchSpec {
    kind: i64 = 7,
    glob: const u8[:] = "",
    relative: bool = false,
    base: const u8[:] = "",
}

fn watch_spec(node: json::WireNode?) -> WatchSpec, bool {
    let pattern,kind = watch_pair(node,"globPattern","kind");
    var spec = WatchSpec {};
    if rpc::nonnull(kind) {
        let value,number = json::as_i64(kind);
        if !number || value < 0 || value > 7 { return spec,false; }
        spec.kind = value;
    }
    let glob,literal = json::as_string(pattern);
    if literal { spec.glob = glob; return spec,true; }
    let base,pattern_text = watch_pair(pattern,"baseUri","pattern");
    let relative,named = json::as_string(pattern_text);
    if !named { return spec,false; }
    spec.glob = relative;
    spec.relative = true;
    let uri,plain = json::as_string(base);
    if plain { spec.base = uri; return spec,true; }
    let url,name = watch_pair(base,"uri","name");
    let value,address = json::as_string(url);
    let _,folder = json::as_string(name);
    spec.base = value;
    return spec,address && folder;
}

fn watch_options(options: json::WireNode?) -> json::WireNode? {
    if !rpc::array(options) { return json::member(options,"watchers"); }
    if rpc::nth(options,1) != null { return null; }
    return rpc::first(options);
}

fn register(w: Watchers&, id: const u8[:], options: json::WireNode?) {
    // A malformed replacement leaves the whole old registration intact.
    let items .= watch_options(options);
    if !rpc::array(items) { return; }
    var specs: WatchSpec[>..] = [];
    var watch .= rpc::first(items);
    while watch {
        let spec,valid = watch_spec(watch);
        if !valid { return; }
        specs.push(spec);
        watch .= watch.next;
    }
    unregister(w, id);
    var first = true;
    var prefix: u8[>..] = [];
    for spec in specs {
        prefix.clear();
        // URL decoding is lazy in helix_stdx. A non-file URL disables
        // just this entry, leaving its siblings registered.
        if spec.relative && !decode_uri(spec.base,prefix) { continue; }
        let key = if first { w.bytes.len } else { -1 };
        if first { svc_pool::add(w.bytes,id); first = false; }
        let p = w.bytes.len;
        svc_pool::add(w.bytes,prefix);
        let at = w.bytes.len;
        svc_pool::add(w.bytes,spec.glob);
        let entry = Watcher { id:key, kind:spec.kind, base:p, pattern:at, end:w.bytes.len };
        svc_pool::push(watcher_pool,w.watchers,entry);
    }
}

// Path::strip_prefix compares components. Discard separators and dot
// components at each edge of the remaining slice, preserving its interior
// and treating ".." as a literal component.
fn watch_component(file: const u8[:], at: i64&) -> i64 {
    while at < file.len {
        if file[at] == '/' { at++; continue; }
        let start = at;
        while at < file.len && file[at] != '/' { at++; }
        if file[start..at] != "." { return start; }
    }
    at
}

fn watch_suffix(file: const u8[:], base: const u8[:]) -> const u8[:], bool {
    if base.len == 0 { return file,true; }
    if !starts_with(file,"/") { return "",false; }
    var a = 0;
    var b = 0;
    while a < base.len {
        let start = watch_component(base,a);
        if a == start { break; }
        let part = watch_component(file,b);
        if base[start..a] != file[part..b] { return "",false; }
    }
    let first = watch_component(file,b);
    var past = file.len;
    while past > first {
        if file[past-1] == '/' { past--; }
        else if past >= first+2 && file[past-2..past] == "/." { past -= 2; }
        else { break; }
    }
    return file[first..past],true;
}

fn watched(w: const Watchers&, file: const u8[:], typ: i64) -> bool {
    if typ < 1 || typ > 3 { return false; }
    for watcher in svc_pool::view(watcher_pool, w.watchers) {
        if (watcher.kind & (1 << (typ - 1))) == 0 { continue; }
        let base = svc_pool::bytes(w.bytes)[watcher.base..watcher.pattern];
        let pattern = svc_pool::bytes(w.bytes)[watcher.pattern..watcher.end];
        let relative, inside = watch_suffix(file, base);
        if inside && glob(pattern, relative, false, true) { return true; }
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
