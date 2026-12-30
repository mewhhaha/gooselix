// helix-lsp/src/file_operations.rs
namespace lsp;

import loader.glob;
import lsp.lib;

// File operations use GlobBuilder defaults. Dynamic file watchers use
// literal_separator(true), so their single stars cannot span directories.
fn glob(pattern: const u8[:], name: const u8[:], ignore_case: bool, watcher: bool = false) -> bool {
    var p: u8[>..] = [];
    var s: u8[>..] = [];
    if ignore_case {
        p.append(pattern);
        s.append(name);
        for &c in p { if c >= 'A' && c <= 'Z' { c += 32; } }
        for &c in s { if c >= 'A' && c <= 'Z' { c += 32; } }
    }
    var set = glob::Set {};
    let mode = if watcher { glob::Mode.Lsp } else { glob::Mode.Language };
    let code, ok = glob::compile_set(set, if ignore_case { p[..] } else { pattern }, mode);
    ok && glob::matches(set, code, if ignore_case { s[..] } else { name })
}

fn has_interest(options: json::WireNode?, file: const u8[:], directory: bool) -> bool {
    var filter .= rpc::first(json::member(options, "filters"));
    while filter {
        let scheme = rpc::string(filter, "scheme");
        let pattern .= json::member(filter, "pattern");
        let matches = rpc::string(pattern, "matches");
        let ignore = rpc::boolean(json::member(pattern, "options"), "ignoreCase");
        if (scheme.len == 0 || scheme == "file") &&
           (matches.len == 0 || matches == (if directory { "folder" } else { "file" })) &&
           glob(rpc::string(pattern, "glob"), file, ignore) { return true; }
        filter .= filter.next;
    }
    false
}
