// Messages for rejected values in Helix's serde data types. The caller
// supplies the expected type as it appears in the source deserializer.
namespace serde;
import stdx.json_tree;
import core.chars;
import core.unicode_tables;

fn float_value(err: u8[>..]&, value: f64) {
    var digits: u8[>..] = [];
    json::format_number(digits, value);
    let at = find(digits, "e");
    if at > 0 && digits[at + 1] != '-' {
        format(err, digits[..at + 1], "+", digits[at + 1..]);
    } else { err.append(digits); }
}

// Serde quotes unexpected string values using Rust's Debug escaping,
// including non-printing characters and combining marks.
fn debug_string(out: u8[>..]&, value: const u8[:]) {
    out.push('"');
    var p = 0;
    while p < value.len {
        let c, next = hx::decode_char(value, p);
        if c == '\n' { out.append("\\n"); }
        else if c == '\r' { out.append("\\r"); }
        else if c == '\t' { out.append("\\t"); }
        else if c == 0 { out.append("\\0"); }
        else if c == '"' || c == '\\' { out.push('\\'); out.push(c as u8); }
        else if c >= ' ' && c < 127 { out.push(c as u8); }
        else {
            let category = hx::char_category_id(c);
            let extending = (hx::unicode_attrs(c) & 15) == ucd::GCB_EXTEND && !(c >= 0x1f3fb && c <= 0x1f3ff);
            if category == 0 || category >= 23 || extending {
                out.append("\\u{");
                format_uint(out, c as u64, 16);
                out.push('}');
            } else { out.append(value[p..next]); }
        }
        p = next;
    }
    out.push('"');
}

fn unexpected(node: json::WireNode?, expected: const u8[:], err: u8[>..]&, value: bool = false) {
    guard node else { return; }
    err.append(if value { "invalid value: " } else { "invalid type: " });
    match node.val {
        Null => { err.append("null"); },
        Bool b => { format(err, "boolean \x60", if b.v { "true" } else { "false" }, "\x60"); },
        Int value => { format(err, "integer \x60", value.v, "\x60"); },
        UInt value => { err.append("integer \x60"); format_uint(err, value.v); err.push(96); },
        Num n => { err.append("floating point \x60"); float_value(err, n.v); err.push(96); },
        Str s => { err.append("string "); debug_string(err, s.s); },
        Arr => { err.append("sequence"); },
        Obj => { err.append("map"); },
    }
    err.append(", expected ");
    err.append(expected);
}
