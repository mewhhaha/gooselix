// helix-lsp/src/file_operations.rs
namespace lsp;

import core.syntax;
import lsp.lib;

fn glob(pattern: const u8[:], name: const u8[:], ignore_case: bool) -> bool {
    var p: u8[>..] = [];
    var s: u8[>..] = [];
    p.append(pattern);
    s.append(name);
    if ignore_case {
        for &c in p { if c >= 'A' && c <= 'Z' { c += 32; } }
        for &c in s { if c >= 'A' && c <= 'Z' { c += 32; } }
    }
    fn matches(candidate: const u8[:]) -> bool {
        return syntax::glob_matches(candidate, s) ||
               (starts_with(candidate, "**/") && syntax::glob_matches(candidate[3..], s));
    }
    let open = find(p, "{");
    let close = find(p, "}");
    if open < 0 || close <= open { return matches(p); }
    for option in split(p[open + 1..close], ',') {
        var expanded: u8[>..] = [];
        expanded.append(p[..open]);
        expanded.append(option);
        expanded.append(p[close + 1..]);
        if matches(expanded) { return true; }
    }
    false
}

fn has_interest(options: json::Node?, file: const u8[:], directory: bool) -> bool {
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
