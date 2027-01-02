// helix-stdx/src/env.rs::expand_impl and path.rs::expand.
// Parameter defaults are literal, including nested dollar signs and
// braces. The assignment forms do not change the process environment.
namespace path;
import os;
import core.chars;
import core.search.classes;
import stdx.path;

fn expand_variables(text: const u8[:], out: u8[>..]&) {
    var p = 0;
    while p < text.len {
        if text[p] != '$' || p + 1 == text.len { out.push(text[p]); p++; continue; }
        let braced = text[p + 1] == '{';
        let start = p + (if braced { 2 } else { 1 });
        var end = start;
        var fallback = false;
        var check_empty = false;
        var tail = 0;
        var last = 0;
        if braced {
            // Match the alternatives in helix_stdx::env::expand_impl
            // in regex priority order. For example, a colon delimiter
            // takes priority over an earlier dash in the variable name.
            var colon = -1;
            var dash = -1;
            var equal = -1;
            while end < text.len && text[end] != '}' {
                let b = text[end];
                if colon < 0 && b == ':' { colon = end; }
                if dash < 0 && b == '-' { dash = end; }
                if equal < 0 && b == '=' { equal = end; }
                end += 1;
            }
            check_empty = colon > start && colon+1 < end &&
                          (text[colon+1] == '-' || text[colon+1] == '=');
            if check_empty { end = colon; }
            else if dash > start { end = dash; }
            else if equal > start { end = equal; }
            if end == start { out.push('$'); p += 1; continue; }
            fallback = end < text.len && text[end] != '}';
            tail = end + (if check_empty { 2 } else if fallback { 1 } else { 0 });
            last = tail;
            var depth = 0;
            while last < text.len {
                if text[last] == '{' { depth += 1; }
                if text[last] == '}' {
                    if depth == 0 { break; }
                    depth -= 1;
                }
                last += 1;
            }
            if last == text.len { out.append(text[p..]); return; }
        } else {
            while end < text.len && hxre::word_char(hx::char_at(text, end), false) {
                end = hx::next_char(text, end);
            }
        }
        if end == start { out.push('$'); p++; continue; }
        var value: u8[>..] = [];
        let ok = env(text[start..end], value);
        if fallback && (!ok || (check_empty && value.len == 0)) { out.append(text[tail..last]); }
        else if ok { out.append(value); }
        p = if braced { last + 1 } else { end };
    }
}

fn expand(source: const u8[:], out: u8[>..]&) {
    var raw: u8[>..] = [];
    expand_tilde(source, raw);
    expand_variables(raw, out);
}
