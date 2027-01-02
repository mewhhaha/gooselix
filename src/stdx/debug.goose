// Rust Debug formatting for the scalar and string values shown by
// character-info, command errors and xtask highlight dumps.
namespace debug;
import std;
import core.chars;
import core.unicode_tables;

fn escaped(out: u8[>..]&, c: i64, quote: u8) {
    if c == '\n' { out.append("\\n"); }
    else if c == '\r' { out.append("\\r"); }
    else if c == '\t' { out.append("\\t"); }
    else if c == 0 { out.append("\\0"); }
    else if c == quote || c == '\\' { out.push('\\'); out.push(c as u8); }
    else if c >= ' ' && c < 127 { out.push(c as u8); }
    else {
        let attrs = hx::unicode_attrs(c);
        let category = (attrs >> 16)&31;
        // Grapheme_Extend includes some spacing marks. The grapheme
        // break class Extend also includes five skin tone modifiers.
        let extend = (attrs&15) == ucd::GCB_EXTEND && !(c >= 0x1f3fb && c <= 0x1f3ff);
        if category == 0 || category >= 23 || extend {
            out.append("\\u{");
            format_uint(out, c as u64, 16);
            out.push('}');
        } else { push_utf8(out, c); }
    }
}

fn character(out: u8[>..]&, c: i64) {
    out.push('\'');
    escaped(out, c, '\'');
    out.push('\'');
}

fn quoted(out: u8[>..]&, text: const u8[:]) {
    out.push('"');
    var at = 0;
    while at < text.len {
        let ch, next = hx::decode_char(text, at);
        escaped(out, ch, '"');
        at = next;
    }
    out.push('"');
}
