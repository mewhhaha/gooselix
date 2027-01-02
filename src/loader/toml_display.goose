// toml::Value as an error message prints it, on one line.
namespace toml;
import std;
import loader.toml_tree;
import loader.toml_value;
import stdx.serde;

fn push_hex(out: u8[>..]&, c: u8) {
    let digits = "0123456789ABCDEF";
    out.push(digits[c >> 4]);
    out.push(digits[c & 15]);
}

// Two quotes in a row end neither kind of multi-line string.
fn escaped(s: const u8[:], multiline: bool, out: u8[>..]&) {
    var quotes = 0;
    for c in s {
        quotes = if c == '"' { quotes+1 } else { 0 };
        if quotes > (if multiline { 2 } else { 0 }) { out.append("\\\""); quotes = 0; }
        else if c == '\\' { out.append("\\\\"); }
        else if c == '\n' && !multiline { out.append("\\n"); }
        else if c == '\t' { out.append("\\t"); }
        else if c == '\r' { out.append("\\r"); }
        else if c == 8 { out.append("\\b"); }
        else if c == 12 { out.append("\\f"); }
        else if (c < 32 && c != '\n') || c == 127 { out.append("\\u00"); push_hex(out, c); }
        else { out.push(c); }
    }
}

fn write_string(s: const u8[:], delimiter: const u8[:], out: u8[>..]&) {
    out.append(delimiter);
    if delimiter.len > 1 && contains(s, '\n') { out.push('\n'); }
    if delimiter[0] == '"' { escaped(s, delimiter.len > 1, out); } else { out.append(s); }
    out.append(delimiter);
}

fn control(s: const u8[:]) -> bool {
    for c in s { if (c < 32 && c != '\t' && c != '\n') || c == 127 { return true; } }
    false
}

// toml_writer prefers other delimiters to escapes.
fn quoted(s: const u8[:], out: u8[>..]&) {
    let plain = !control(s);
    let pretty = plain && !contains(s, '\\');
    let short = !contains(s, '\n');
    let delimiter = if pretty && short && !contains(s, '"') { "\"" }
                    else if plain && short && !contains(s, '\'') { "'" }
                    else if pretty && find(s, "\"\"\"") < 0 { "\"\"\"" }
                    else if plain && find(s, "\'\'\'") < 0 { "\'\'\'" }
                    else if short { "\"" } else { "\"\"\"" };
    write_string(s, delimiter, out);
}

fn quoted_key(s: const u8[:], out: u8[>..]&) {
    let plain = !control(s) && !contains(s, '\n');
    let pretty = plain && !contains(s, '\\') && !contains(s, '"');
    write_string(s, if !pretty && plain && !contains(s, '\'') { "'" } else { "\"" }, out);
}

fn bare_key(key: const u8[:]) -> bool {
    for c in key { if !ascii::is_alnum(c) && c != '_' && c != '-' { return false; } }
    key.len > 0
}

recursive fn display(t: const Tree&, id: i64, out: u8[>..]&) {
    match t.entries[id].value {
        Datetime _ => { out.append(text(t, id)); },
        Text _ => { quoted(text(t, id), out); },
        Integer n => { format(out, n.v); },
        Float n => { serde::rust_float(out, n.v); },
        Bool b => { out.append(if b.v { "true" } else { "false" }); },
        Array => { display_items(t, id, false, out); },
        Tables => { display_items(t, id, false, out); },
        _ => { display_items(t, id, true, out); },
    }
}

recursive fn display_items(t: const Tree&, id: i64, map: bool, out: u8[>..]&) {
    let first = first(t, id);
    if map && first < 0 { out.append("{}"); return; }
    out.append(if map { "{ " } else { "[" });
    each(t, id) { item =>
        if item != first { out.append(", "); }
        if map {
            let key = name(t, item);
            if bare_key(key) { out.append(key); } else { quoted_key(key, out); }
            out.append(" = ");
        }
        display(t, item, out);
    };
    out.append(if map { " }" } else { "]" });
}
