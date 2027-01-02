// Port of helix-core/src/editor_config.rs (EditorConfig 0.17.2).
namespace ec;

import std;
import core.indent;
import core.chars;
import loader.glob;

const STYLE = 0;
const SIZE = 1;
const TAB_WIDTH = 2;
const LINE_ENDING = 3;
const CHARSET = 4;
const TRIM = 5;
const FINAL_NEWLINE = 6;
const LINE_LENGTH = 7;

let KEYS: const u8[:][8] = [
    "indent_style", "indent_size", "tab_width", "end_of_line", "charset",
    "trim_trailing_whitespace", "insert_final_newline", "max_line_length",
];
let ENCODINGS: const u8[:][4] = ["windows-1252", "utf-8", "utf-16le", "utf-16be"];

// A missing property inherits from the ancestor. An explicitly unset or
// invalid one masks the ancestor and retains the document's own default.
struct Properties {
    assigned: bool[8] = [false;8],
    values: i64[8] = [-1;8],
    root: bool = false,
}

fn inherit(closer: Properties&, ancestor: Properties) {
    for i in KEYS.len {
        if !closer.assigned[i] && ancestor.assigned[i] {
            closer.assigned[i] = true;
            closer.values[i] = ancestor.values[i];
        }
    }
}

fn property_value(key: i64, value: const u8[:]) -> i64 {
    if key == STYLE {
        if value == "tab" { return 0; }
        if value == "space" { return 1; }
    } else if key == SIZE || key == TAB_WIDTH || key == LINE_LENGTH {
        if key == SIZE && value == "tab" { return 0; }
        let max_value = if key == LINE_LENGTH { 65535 } else { 255 };
        let number, ok = parse_int(value);
        if ok && number > 0 && number <= max_value { return number; }
    } else if key == LINE_ENDING {
        if value == "lf" { return 0; }
        if value == "crlf" { return 1; }
    } else if key == CHARSET {
        if value == "latin1" { return 0; }
        for encoding, i in ENCODINGS { if i > 0 && value == encoding { return i; } }
    } else if key == TRIM || key == FINAL_NEWLINE {
        if value == "true" { return 1; }
        if value == "false" { return 0; }
    }
    return -1;
}

// Rust str::trim also recognizes Unicode White_Space.
fn trim_field(text: const u8[:]) -> const u8[:] {
    var a = 0;
    var b = text.len;
    while a < b && hx::char_is_space(hx::char_at(text, a)) { a = hx::next_char(text, a); }
    while b > a && hx::char_is_space(hx::char_before(text, b)) { b = hx::prev_char(text, b); }
    return text[a..b];
}

fn properties(pathname: const u8[:], source: const u8[:]) -> Properties, bool {
    var props = Properties {};
    var preamble = true;
    var active = false;
    var patterns = glob::Set {};
    var data: u8[>..] = [];
    for raw in split(source, '\n') {
        let line = trim_field(raw);
        if line.len == 0 || line[0] == ';' || line[0] == '#' { continue; }
        if line.len >= 2 && line[0] == '[' && line[line.len - 1] == ']' {
            preamble = false;
            let section = line[1..line.len - 1];
            data.clear();
            if !glob::relative(section) { data.append("**/"); }
            format_replaced(data, section, "**.", "**/*.");
            let pat, ok = glob::compile_set(patterns, data, glob::Mode.EditorConfig);
            if !ok { return Properties {}, false; }
            active = glob::matches(patterns, pat, pathname);
            continue;
        }
        if !preamble && !active { continue; }
        data.clear();
        data.append(line);
        to_lower(data);
        let before, after, ok = split_once(data, '=');
        if !ok { continue; }
        let key = trim_field(before);
        let value = trim_field(after);
        if preamble {
            if key == "root" { props.root = value == "true"; }
            continue;
        }
        for name, i in KEYS {
            if name == key {
                props.assigned[i] = true;
                props.values[i] = property_value(i, value);
                break;
            }
        }
    }
    return props, true;
}

fn indent_settings(props: Properties) -> i64, i64 {
    let size = props.values[SIZE];
    var tabs = props.values[TAB_WIDTH];
    if tabs < 0 && size > 0 { tabs = size; }
    var indent = props.values[STYLE];
    if indent == 1 {
        indent = 4;
        if size > 0 { indent = size; }
        else if size == 0 && tabs > 0 { indent = tabs; }
        indent = clamp(indent, 1, hx::MAX_INDENT);
    }
    return indent, tabs;
}

// Each document retains the resolved values. Re-read the files when
// the path or configuration changes, not when content is reloaded.
struct Settings {
    indent: i64 = -1,
    tab_width: i64 = -1,
    line_ending: i64 = -1,
    charset: i64 = -1,
    trim_trailing: i64 = -1,
    insert_final_newline: i64 = -1,
    text_width: i64 = -1,
}

fn resolve(props: Properties) -> Settings {
    let indent, tabs = indent_settings(props);
    return Settings { indent, tabs, props.values[LINE_ENDING], props.values[CHARSET],
                      props.values[TRIM], props.values[FINAL_NEWLINE], props.values[LINE_LENGTH] };
}

fn charset(settings: Settings) -> const u8[:] {
    return if settings.charset < 0 { "" } else { ENCODINGS[settings.charset] };
}
