// Feed every scalar as a character and as a one-scalar string through
// the same Debug formatter used by commands, serde and xtask.
import std;
import os;
import stdx.debug;

fn main() {
    var text: u8[>..] = [];
    var out: u8[>..] = [];
    for ch in 0x110000 {
        if 0xd800 <= ch && ch < 0xe000 { continue; }
        debug::character(out, ch);
        out.push(' ');
        text.clear();
        push_utf8(text, ch);
        debug::quoted(out, text);
        out.push('\n');
        if out.len >= 8192 { write_stdout(out); out.clear(); }
    }
    write_stdout(out);
}
