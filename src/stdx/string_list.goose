// An argument list uses a terminator after every item, including the
// last. This distinguishes [], [""], and a final empty argument. NUL
// inside a string cannot be passed to execve. Escape it as 0xff, which
// is never present in UTF-8, and reject that item at the OS boundary.
namespace string_list;
import json;
import loader.toml_grammar;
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
    toml::each(t, id) { item =>
        if !toml::is_string(t, item) { return false; }
        add(out, toml::text(t, item));
    };
    true
}

fn read(raw: const u8[:], out: u8[>..]&) -> bool {
    var t = toml::Tree {};
    read(t, toml::value(t, raw), out)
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
