// globset's ErrorKind for a pattern its parser rejects, in reading order.
namespace glob;
import core.chars;

fn class_error(pattern: const u8[:], pos: i64&, out: u8[>..]&) -> bool {
    var at = pos;
    if at < pattern.len && (pattern[at] == '!' || pattern[at] == '^') { at += 1; }
    var low = -1;
    var range = false;
    while at < pattern.len {
        let c = pattern[at];
        let next = hx::next_char(pattern, at);
        if c == ']' && low >= 0 { pos = next; return false; }
        if range {
            if hx::char_at(pattern, low) > hx::char_at(pattern, at) {
                let first = pattern[low..hx::next_char(pattern, low)];
                format(out, "invalid range; '", first, "' > '", pattern[at..next], "'");
                return true;
            }
            range = false;
        } else if c == '-' && low >= 0 { range = true; } else { low = at; }
        at = next;
    }
    out.append("unclosed character class; missing ']'");
    true
}

fn describe_error(pattern: const u8[:], out: u8[>..]&) {
    var depth = 0;
    var p = 0;
    while p < pattern.len {
        let c = pattern[p];
        p += 1;
        if c == '[' { if class_error(pattern, p, out) { return; } }
        else if c == '{' { depth += 1; }
        else if c == '}' {
            depth -= 1;
            if depth < 0 {
                out.append("unopened alternate group; missing '{' (maybe escape '}' with '[}]'?)");
                return;
            }
        } else if c == '\\' {
            if p == pattern.len { out.append("dangling '\\'"); return; }
            p += 1;
        }
    }
    out.append(if depth > 0 { "unclosed alternate group; missing '}' (maybe escape '{' with '[{]'?)" }
               else { "the character class is not a regular expression" });
}

fn explain(pattern: const u8[:], out: u8[>..]&) {
    format(out, "error parsing glob '", pattern, "': ");
    describe_error(pattern, out);
}
