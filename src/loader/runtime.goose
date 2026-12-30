// helix-loader/src/lib.rs prioritize_runtime_dirs and find_runtime_file.
// The grammar manager writes one runtime. Readers resolve every relative
// path separately, so a user query can inherit a packaged language.
namespace runtime;
import os;
import stdx.path;
import platform.linux;

struct Root { path: u8[..4096] = "" }
var search: Root[>..] = [];
var initialized = false;

fn configuration(out: u8[>..]&) -> bool {
    if env("XDG_CONFIG_HOME",out) && out.len > 0 && out[0] == '/' { return true; }
    out.clear();
    if !env("HOME",out) || out.len == 0 || out[0] != '/' { return false; }
    out.append("/.config");
    true
}

fn installation(out: u8[>..]&) -> bool {
    for name in ["GOOSELIX_RUNTIME","HELIX_RUNTIME"] {
        var dir: u8[>..] = [];
        if env(name,dir) && dir.len > 0 { return path::canonicalize(dir,out); }
    }
    if !configuration(out) { return false; }
    out.append("/gooselix/runtime");
    true
}

fn add_root(parent: const u8[:], child: const u8[:] = "") {
    var full: u8[>..] = [];
    path::join(parent,child,full);
    var resolved: u8[>..] = [];
    if !path::canonicalize(full,resolved) || resolved.len >= 4096 { return; }
    for &entry in search { if entry.path == resolved { return; } }
    var dir = Root {};
    dir.path.append(resolved);
    search.push(dir);
}

fn environment_root(key: const u8[:]) {
    var dir: u8[>..] = [];
    if env(key,dir) && dir.len > 0 { add_root(dir); }
}

fn roots() -> const Root[:] {
    if !initialized {
        initialized = true;
        environment_root("GOOSELIX_RUNTIME");
        var config: u8[>..] = [];
        if configuration(config) {
            add_root(config,"gooselix/runtime");
            add_root(config,"helix/runtime");
        }
        environment_root("HELIX_RUNTIME");
        var executable: u8[4096] = [0;4096];
        let n = unix::hx_readlink("/proc/self/exe",executable[..]);
        if n > 0 && n < executable.len { add_root(path::parent(executable[..n]),"runtime"); }
    }
    search
}

fn locate(relative: const u8[:], out: u8[>..]&) -> bool {
    let at = out.len;
    for &root in roots() {
        path::join(root.path,relative,out);
        if path::metadata(out[at..]).exists { return true; }
        out.pop_n(out.len-at);
    }
    false
}
