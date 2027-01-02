// An argument list uses a terminator after every item, including the
// last. This distinguishes [], [""], and a final empty argument. NUL
// inside a string cannot be passed to execve. Escape it as 0xff, which
// is never present in UTF-8, and reject that item at the OS boundary.
namespace string_list;
import json;
import loader.toml;
import loader.toml_tree;
import loader.toml_value;

fn usable(data: const u8[:]) -> bool { !contains(data, 255) }

fn escape(out: u8[>..]&, item: const u8[:]) {
    for c in item { out.push(if c == 0 { 255 } else { c }); }
}

fn add(out: u8[>..]&, item: const u8[:]) {
    escape(out, item);
    out.push(0);
}

fn read(t: const toml::Tree&, id: i64, out: u8[>..]&) -> bool {
    if !toml::is_array(t, id) { return false; }
    var i = toml::first(t, id);
    while i >= 0 {
        if !toml::is_string(t, i) { return false; }
        add(out, toml::text(t, i));
        i = t.entries[i].next;
    }
    true
}

fn read(raw: const u8[:], out: u8[>..]&) -> bool {
    let source = trim(raw);
    if source.len < 2 || source[0] != '[' || source[source.len-1] != ']' { return false; }
    for value in toml::elements(source) {
        let start = out.len;
        if !toml::decode(value, out) { return false; }
        for &c in out[start..] { if c == 0 { c = 255; } }
        out.push(0);
    }
    true
}

fn write(data: const u8[:], out: u8[>..]&) {
    out.push('[');
    var start = 0;
    for c, i in data {
        if c != 0 { continue; }
        if start > 0 { out.push(','); }
        let item = data[start..i];
        if usable(item) { json::format_string(out, item); }
        else {
            var text: u8[>..] = [];
            for b in item { text.push(if b == 255 { 0 } else { b }); }
            json::format_string(out, text);
        }
        start = i+1;
    }
    out.push(']');
}
