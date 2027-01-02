// TOML values passed to a language server or debug adapter become
// serde_json::Value. Keep decoded keys literal, including dots, and emit
// signed integers without routing them through a floating-point number.
namespace toml;
import loader.toml_tree;
import loader.toml_value;
import stdx.serde;

recursive fn write_json(t: const Tree&, id: i64, out: u8[>..]&) {
    if id < 0 { out.append("null"); return; }
    let entry = t.entries[id];
    if is_string(t, id) { json::format_string(out, text(t, id)); return; }
    if entry.kind == Kind.Integer { format(out, entry.value); return; }
    if entry.kind == Kind.Float { serde::float_value(out, entry.number); return; }
    if entry.kind == Kind.Bool { json::format_bool(out, entry.value == 1); return; }
    let map = table(entry.kind);
    out.push(if map { '{' } else { '[' });
    var i = entry.first;
    while i >= 0 {
        if i != entry.first { out.push(','); }
        if map { json::format_key(out, name(t, i)); }
        write_json(t, i, out);
        i = t.entries[i].next;
    }
    out.push(if map { '}' } else { ']' });
}
