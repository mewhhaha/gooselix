// TOML values passed to a language server or debug adapter become
// serde_json::Value. Keep decoded keys literal, including dots, and emit
// signed integers without routing them through a floating-point number.
namespace toml;
import loader.toml_tree;
import loader.toml_value;
import stdx.serde;

recursive fn write_json(t: const Tree&, id: i64, out: u8[>..]&) {
    if id < 0 { out.append("null"); return; }
    match t.entries[id].value {
        Text _ => { json::format_string(out, text(t, id)); },
        Datetime _ => { json::format_string(out, text(t, id)); },
        Integer n => { format(out, n.v); },
        Float n => { serde::float_value(out, n.v); },
        Bool b => { json::format_bool(out, b.v); },
        Array => { json_items(t, id, false, out); },
        Tables => { json_items(t, id, false, out); },
        _ => { json_items(t, id, true, out); },
    }
}

recursive fn json_items(t: const Tree&, id: i64, map: bool, out: u8[>..]&) {
    out.push(if map { '{' } else { '[' });
    each(t, id) { item =>
        if item != first(t, id) { out.push(','); }
        if map { json::format_key(out, name(t, item)); }
        write_json(t, item, out);
    };
    out.push(if map { '}' } else { ']' });
}
