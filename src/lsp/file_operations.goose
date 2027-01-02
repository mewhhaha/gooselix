// helix-lsp/src/file_operations.rs
namespace lsp;

import loader.glob;
import lsp.lib;

// File operations use GlobBuilder defaults. Dynamic file watchers use
// literal_separator(true), so their single stars cannot span directories.
fn glob(pattern: const u8[:], name: const u8[:], ignore_case: bool, watcher: bool = false) -> bool {
    var s: u8[>..] = [];
    if ignore_case {
        s.append(name);
        for &c in s { if c >= 'A' && c <= 'Z' { c += 32; } }
    }
    var set = glob::Set {};
    let mode = if watcher { glob::Mode.Lsp } else { glob::Mode.Default };
    let code, ok = glob::compile_set(set, pattern, mode, ignore_case);
    ok && glob::matches(set, code, if ignore_case { s[..] } else { name })
}

fn has_interest(options: json::WireNode?, file: const u8[:], directory: bool) -> bool {
    var filter .= rpc::first(json::member(options, "filters"));
    while filter {
        let scheme .= json::member(filter, "scheme");
        let pattern .= json::member(filter, "pattern");
        let matches = rpc::string(pattern, "matches");
        let ignore = rpc::boolean(json::member(pattern, "options"), "ignoreCase");
        if (!rpc::nonnull(scheme) || rpc::text(scheme) == "file") &&
           (matches.len == 0 || matches == (if directory { "folder" } else { "file" })) &&
           glob(rpc::string(pattern, "glob"), file, ignore) { return true; }
        filter .= filter.next;
    }
    false
}
