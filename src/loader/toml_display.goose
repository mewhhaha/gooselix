// toml::Value as an error message prints it, on one line.
namespace toml;
import std;
import loader.toml_tree;
import loader.toml_value;
import stdx.serde;

fn escaped(s: const u8[:], out: u8[>..]&) {
    out.push('"');
    for c in s {
        if c == '"' || c == '\\' { out.push('\\'); out.push(c); }
        else if c == '\n' { out.append("\\n"); }
        else if c == '\t' { out.append("\\t"); }
        else if c == '\r' { out.append("\\r"); }
        else if c < 32 || c == 127 { out.append("\\u00"); push_hex(out,c); }
        else { out.push(c); }
    }
    out.push('"');
}

fn push_hex(out: u8[>..]&, c: u8) {
    let digits = "0123456789ABCDEF";
    out.push(digits[c >> 4]);
    out.push(digits[c & 15]);
}

// toml_writer prefers other delimiters to escaped quotes.
fn quoted(s: const u8[:], out: u8[>..]&) {
    var control = false;
    for c in s { if (c < 32 && c != '\t') || c == 127 { control = true; } }
    let slash = contains(s,'\\');
    if control || (!slash && !contains(s,'"')) { escaped(s,out); }
    else if !contains(s,'\'') { format(out,"'",s,"'"); }
    else if !slash && find(s,"\"\"\"") < 0 { format(out,"\"\"\"",s,"\"\"\""); }
    else { escaped(s,out); }
}

fn bare_key(key: const u8[:]) -> bool {
    for c in key { if !ascii::is_alnum(c) && c != '_' && c != '-' { return false; } }
    key.len > 0
}

recursive fn display(t: const Tree&, id: i64, out: u8[>..]&) {
    let entry = t.entries[id];
    if entry.kind == Kind.Datetime { out.append(text(t,id)); return; }
    if is_string(t,id) { quoted(text(t,id),out); return; }
    if entry.kind == Kind.Integer { format(out,entry.value); return; }
    if entry.kind == Kind.Float { serde::rust_float(out,entry.number); return; }
    if entry.kind == Kind.Bool { out.append(if entry.value == 1 { "true" } else { "false" }); return; }
    let map = table(entry.kind);
    if map && entry.first < 0 { out.append("{}"); return; }
    out.append(if map { "{ " } else { "[" });
    var i = entry.first;
    while i >= 0 {
        if i != entry.first { out.append(", "); }
        if map {
            let key = name(t,i);
            if bare_key(key) { out.append(key); } else { quoted(key,out); }
            out.append(" = ");
        }
        display(t,i,out);
        i = t.entries[i].next;
    }
    out.append(if map { " }" } else { "]" });
}
