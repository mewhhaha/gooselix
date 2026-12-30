// helix-view/src/editor.rs -- validation shared between TOML configuration
// and the JSON values used by the option commands.
namespace config;
import core.chars;
import loader.toml;
import term.commands.setting_names;

fn text_option(name: const u8[:]) -> bool {
    if name == "soft-wrap.wrap-indicator" || starts_with(name,"whitespace.render.") ||
       ends_with(name,".command") { return true; }
    for key,i in keys::SETTINGS { if key == name { return keys::STRING_SETTING[i]; } }
    return false;
}

fn array_option(name: const u8[:]) -> bool {
    if name == "rulers" || name == "shell" || name == "gutters" || name == "gutters.layout" ||
       name == "workspace-lsp-roots" || name == "workspace-trust.trusted" || ends_with(name,".args") {
        return true;
    }
    if starts_with(name,"statusline.") {
        let field = name[11..];
        return field == "left" || field == "center" || field == "right" ||
               field == "diagnostics" || field == "workspace-diagnostics";
    }
    return false;
}

fn group_option(key: const u8[:]) -> bool {
    if key.len == 0 || key == "auto-pairs" || key == "terminal" ||
       key == "clipboard-provider" || key == "clipboard-provider.custom" ||
       key == "whitespace.render" { return true; }
    if starts_with(key,"clipboard-provider.custom.") {
        let name = key[26..];
        return name == "yank" || name == "paste" || name == "yank-primary" ||
               name == "paste-primary" || name == "primary-yank" || name == "primary-paste";
    }
    for field in keys::SETTINGS {
        if field.len > key.len && field[key.len] == '.' && starts_with(field,key) { return true; }
    }
    return false;
}

fn quoted(raw: const u8[:]) -> bool {
    raw.len > 0 && (raw[0] == '"' || raw[0] == '\'')
}

fn valid_array(name: const u8[:], raw: const u8[:]) -> bool {
    if raw.len < 2 || raw[0] != '[' || raw[raw.len-1] != ']' { return false; }
    for item in toml::elements(raw) {
        if name == "rulers" {
            let n,ok = parse_int(item);
            if !ok || n < 0 || n > 65535 { return false; }
        } else if !quoted(item) { return false; }
    }
    return true;
}

fn unique_alphabet(value: const u8[:]) -> bool {
    // De-duplicate Unicode scalar values, including supplementary characters.
    var seen: i64[>..] = [];
    var i = 0;
    while i < value.len {
        let ch,next = hx::decode_char(value,i);
        seen.push(ch);
        i = next;
    }
    sort(seen) { a,b => a < b };
    for ch,j in seen { if j > 0 && ch == seen[j-1] { return false; } }
    return true;
}

// Keep enum diagnostics in declaration order, independent of how each
// renderer indexes its internal style tables.
fn variants(name: const u8[:]) -> const u8[:] {
    if name == "line-number" { return "absolute relative"; }
    if name == "bufferline" { return "never always multiple"; }
    if name == "buffer-picker.start-position" { return "current previous"; }
    if name == "clipboard-provider" { return "pasteboard wayland x-clip x-sel win32-yank tmux termux termcode custom none"; }
    if starts_with(name,"cursor-shape.") { return "block bar underline hidden"; }
    if name == "default-line-ending" { return "native lf crlf"; }
    if name == "end-of-line-diagnostics" || name == "inline-diagnostics.cursor-line" ||
       name == "inline-diagnostics.other-lines" { return "disable hint info warning error"; }
    if name == "indent-heuristic" { return "simple tree-sitter hybrid"; }
    if name == "kitty-keyboard-protocol" { return "auto disabled enabled"; }
    if name == "popup-border" { return "none all popup menu"; }
    if name == "workspace-trust.level" { return "none servers insecure"; }
    return "";
}
