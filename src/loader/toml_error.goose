// toml::de::Error prints a fault with the line it is on. Both config.toml
// and languages.toml messages use it, at startup and after a reload.
namespace toml;
import std;
import core.chars;
import loader.toml_tree;

fn spaces(out: u8[>..]&, count: i64) {
    for _ in count { out.push(' '); }
}

fn explain(text: const u8[:], at: Span, message: const u8[:], out: u8[>..]&) {
    let target = min(at.start, max(0, text.len-1));
    let first = rfind(text[..target], "\n")+1;
    var line = 1;
    for c in text[..first] { if c == '\n' { line += 1; } }
    var column = at.start-target;
    var p = first;
    while p < target { p = hx::next_char(text, p); column += 1; }
    // The crate counts bytes when the fault begins at a wide character.
    if target < text.len && text[target] >= 128 { column = target-first; }
    let rest = find(text[first..], "\n");
    let content = if rest < 0 { text[first..] } else { text[first..first+rest] };
    var digits: u8[..24] = "";
    format(digits, line);
    format(out, "TOML parse error at line ", line, ", column ", column+1, "\n");
    spaces(out, digits.len+1);
    format(out, "|\n", line, " | ", content, "\n");
    spaces(out, digits.len+1);
    out.push('|');
    spaces(out, column+1);
    out.push('^');
    for _ in min(at.end-at.start, content.len-column)-1 { out.push('^'); }
    format(out, "\n", message, "\n");
}

// Why document() rejected the text.
fn explain_fault(t: const Tree&, text: const u8[:], out: u8[>..]&) {
    if t.fault.start < 0 { out.append("The document is not valid UTF-8 or is too large\n"); return; }
    explain(text, Span { t.fault.start, t.fault.end }, t.fault.message, out);
}
