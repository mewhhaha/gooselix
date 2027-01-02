// Batch interface for tests/tui_markdown.py. The empty theme exposes the
// emphasis modifiers supplied by Markdown itself, without theme overrides.
import std;
import os;
import view.theme;
import term.ui.markdown;

fn link_folds() {
    var out: u8[>..] = [];
    for ch in 0..0x110000 {
        if ch >= 0xd800 && ch <= 0xdfff { continue; }
        let start = out.len;
        out.push(0);
        tui::md_fold(out, ch);
        out[start] = (out.len-start-1) as u8;
    }
    write_stdout(out);
}

fn main() {
    if arg_count() > 1 && args()[1] == "--fold" { link_folds(); return; }
    var input: u8[>..] = [];
    var out: u8[>..] = [];
    var doc = tui::Markdown {};
    var theme = tui::Theme {};
    read_stdin(input);
    for source in split(input, '\0') {
        tui::parse_markdown(doc, theme, source);
        out.append(doc.text);
        out.push('\0');
        let start = out.len;
        out.resize(start+doc.text.len, '0');
        for span in doc.spans {
            let mods = span.style.add;
            let mask = (mods & 5) | ((mods & tui::CROSSED_OUT) >> 7);
            assert(span.start >= 0 && span.start <= span.end && span.end <= doc.text.len);
            for &ch in out[start+span.start..start+span.end] { ch = ('0'+mask) as u8; }
        }
        out.push('\0');
    }
    write_stdout(out);
}
