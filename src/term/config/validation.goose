// helix-view/src/editor.rs -- validation shared between TOML configuration
// and the JSON values used by the option commands.
namespace config;
import core.chars;
import view.setting_names;
import term.config.field_table;

fn group_index(name: const u8[:]) -> i64 {
    for group, i in GROUPS { if group.path == name { return i; } }
    return -1;
}

fn member_index(fields: const u8[:], key: const u8[:]) -> i64 {
    var i = 0;
    for field in split(fields, ' ') {
        if field == key { return i; }
        i += 1;
    }
    return -1;
}

fn member_at(fields: const u8[:], index: i64) -> const u8[:] {
    var i = 0;
    for field in split(fields, ' ') {
        if i == index { return field; }
        i += 1;
    }
    return "";
}

fn ignored_member(group: i64, name: const u8[:], key: const u8[:]) -> bool {
    if name == "whitespace.render" {
        return member_index("default space nbsp nnbsp tab newline", key) < 0;
    }
    return group >= 0 && !GROUPS[group].strict && member_index(GROUPS[group].fields, key) < 0;
}

fn array_option(setting: tui::Setting) -> bool {
    match setting {
        Rulers, Shell, GuttersLayout, WorkspaceLspRoots, WorkspaceTrustTrusted, TerminalArgs, ClipboardArgs,
        StatuslineLeft, StatuslineCenter, StatuslineRight, StatuslineDiagnostics, StatuslineWorkspaceDiagnostics => true,
        _ => false,
    }
}

fn unique_alphabet(value: const u8[:]) -> bool {
    // De-duplicate Unicode scalar values, including supplementary characters.
    var seen: i64[>..] = [];
    var i = 0;
    while i < value.len {
        let ch, next = hx::decode_char(value, i);
        seen.push(ch);
        i = next;
    }
    sort(seen) { a, b => a < b };
    for ch, j in seen { if j > 0 && ch == seen[j-1] { return false; } }
    return true;
}

// Keep enum diagnostics in declaration order, independent of how each
// renderer indexes its internal style tables.
fn variants(setting: tui::Setting) -> const u8[:] {
    match setting {
        LineNumber => "absolute relative",
        Bufferline => "never always multiple",
        BufferPickerStartPosition => "current previous",
        ClipboardProvider => "pasteboard wayland x-clip x-sel win32-yank tmux termux termcode custom none",
        CursorShapeNormal, CursorShapeInsert, CursorShapeSelect => "block bar underline hidden",
        DefaultLineEnding => "native lf crlf",
        EndOfLineDiagnostics, InlineDiagnosticsCursorLine, InlineDiagnosticsOtherLines => "disable hint info warning error",
        IndentHeuristic => "simple tree-sitter hybrid",
        KittyKeyboardProtocol => "auto disabled enabled",
        PopupBorder => "none all popup menu",
        WorkspaceTrustLevel => "none servers insecure",
        _ => "",
    }
}
