// helix-term/src/handlers/completion/path.rs. A path completion targets
// filename prefixes in the same directory as the primary cursor only.
namespace svc;

import os;
import stdx.path;
import core.completion;
import lsp.lib;
import lsp.state;
import lsp.result;

fn expand_path_variables(text: const u8[:], out: u8[>..]&) {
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
            var depth = 1;
            var at = start;
            while at < text.len && depth > 0 {
                if text[at] == '{' { depth++; }
                if text[at] == '}' { depth--; }
                at++;
            }
            if depth != 0 { out.append(text[p..]); return; }
            last = at - 1;
            while end < last {
                check_empty = end + 1 < last && text[end] == ':' &&
                              (text[end + 1] == '-' || text[end + 1] == '=');
                if check_empty || text[end] == '-' || text[end] == '=' {
                    tail = end + (if check_empty { 2 } else { 1 });
                    fallback = true;
                    break;
                }
                end++;
            }
        } else {
            while end < text.len && hx::char_is_word(hx::char_at(text, end)) {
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

// Return the byte gap in the original spelling, including percent-encoded
// characters. Directory comparison uses decoded, expanded, normalized paths.
fn path_at_cursor(cursor: i64, folder: u8[>..]&, filename: u8[>..]&) -> i64 {
    let source = completion::path_prefix(buffer.text, cursor);
    if source.len == 0 { return -1; }
    var raw: u8[>..] = [];
    if starts_with(source, "file://") {
        if !lsp::decode_uri(source, raw) { return -1; }
    } else { path::expand_tilde(source, raw); }
    var expanded: u8[>..] = [];
    expand_path_variables(raw, expanded);
    if expanded.len == 0 { return -1; }
    let size = completion::source_filename_len(source);
    if size != 0 { filename.append(path::basename(expanded)); }
    let dir = expanded[..expanded.len - filename.len];
    var full: u8[>..] = [];
    path::join(if buffer.path.len > 0 { path::parent(buffer.path) } else { buffer.cwd[..] }, dir, full);
    if !path::canonicalize(full, folder) { return -1; }
    cursor - size
}

fn path_ranges(cursor: i64, target: hx::Range, out: hx::Range[>..]&) {
    out.push(target);
    var parent: u8[>..] = [];
    var file: u8[>..] = [];
    if path_at_cursor(cursor, parent, file) < 0 { return; }
    var previous = -1;
    var candidate: u8[>..] = [];
    for r, i in buffer.ranges {
        if i == buffer.primary { continue; }
        let pos = hx::cursor(buffer.text, r);
        file.clear();
        candidate.clear();
        let start = path_at_cursor(pos, candidate, file);
        if start <= previous || candidate != parent || (start <= target.head && target.anchor <= pos) { continue; }
        out.push(hx::range(start, pos));
        previous = pos;
    }
    sort(out) { a, b => a.anchor < b.anchor };
}

fn path_kind(mode: i64) -> const u8[:] {
    let t = mode & 0xf000;
    if t == 0xa000 { return "link"; }
    if t == 0x4000 { return "folder"; }
    if t == 0x6000 { return "block"; }
    if t == 0xc000 { return "socket"; }
    if t == 0x2000 { return "char_device"; }
    if t == 0x1000 { return "fifo"; }
    "file"
}

fn path_documentation(item: Item, label: const u8[:], out: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    var file: u8[>..] = [];
    if path_at_cursor(item.index, dir, file) < 0 { return false; }
    var full: u8[>..] = [];
    var home: u8[>..] = [];
    path::join(dir, label, full);
    format(out, "type: \x60", path_kind(item.col), "\x60\npermissions: \x60[");
    let masks = "rwxrwxrwx";
    for ch, i in masks {
        if (item.col & (256 >> i)) != 0 { out.push(ch); }
        else { out.push('-'); }
    }
    out.append("]\x60\nfull path: \x60");
    if env("HOME", home) && home.len > 0 && full.len > home.len && starts_with(full, home) && full[home.len] == '/' {
        out.push('~');
        out.append(full[home.len..]);
    } else { out.append(full); }
    out.push('\x60');
    true
}
