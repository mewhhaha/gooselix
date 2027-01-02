// The options of helix-view/src/editor.rs that change how a view is drawn.
// Values are read and written as the text of a command or a config file.
namespace tui;
import std;
import stdx.named;
import binary;
import core.chars;
import loader.toml;
import view.graphics;
import view.layout_options;
import view.setting_names;

// Get appends to the output, Set reads the value.
enum Access { Get, Set }

fn setting_row(name: const u8[:]) -> NamedSetting {
    for row in SETTINGS { if row.name == name { return row; } }
    for row in MORE_SETTINGS { if row.name == name { return row; } }
    NamedSetting { name, Setting.Unknown, false }
}

fn setting_named(name: const u8[:]) -> Setting { setting_row(name).setting }

fn flag(target: bool&, access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(if target { "true" } else { "false" }); },
        Set => {
            if value != "true" && value != "false" { return false; }
            target = value == "true";
        },
    }
    true
}

fn integer(target: i64&, access: Access, value: const u8[:], out: u8[>..]&, lo: i64, hi: i64) -> bool {
    match access {
        Get => { format(out, target); },
        Set => {
            let n, ok = parse_int(value);
            if !ok || n < lo || n > hi { return false; }
            target = n;
        },
    }
    true
}

// One of the values that have a name.
fn choice<T>(target: T&, known: const Named<T>[:], access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { for item in known { if item.value == target { out.append(item.name); } } },
        Set => {
            let chosen, valid = known.named(value);
            if !valid { return false; }
            target = chosen;
        },
    }
    true
}

// The least severe level that is shown.
let DIAGNOSTIC_FILTERS: Named<i64>[5] = [
    Named { "disable", 0 }, Named { "error", 1 }, Named { "warning", 2 }, Named { "info", 3 }, Named { "hint", 4 },
];
let BUFFERLINES: Named<Bufferline>[3] = [
    Named { "never", Bufferline.Never }, Named { "multiple", Bufferline.Multiple }, Named { "always", Bufferline.Always },
];
let POPUP_BORDERS: Named<PopupBorder>[4] = [
    Named { "none", PopupBorder.None }, Named { "all", PopupBorder.All },
    Named { "popup", PopupBorder.Popup }, Named { "menu", PopupBorder.Menu },
];
let KEYBOARD_PROTOCOLS: Named<KeyboardProtocol>[3] = [
    Named { "auto", KeyboardProtocol.Auto }, Named { "disabled", KeyboardProtocol.Disabled },
    Named { "enabled", KeyboardProtocol.Enabled },
];
let CURSOR_SHAPES: Named<CursorShape>[4] = [
    Named { "block", CursorShape.Block }, Named { "bar", CursorShape.Bar },
    Named { "underline", CursorShape.Underline }, Named { "hidden", CursorShape.Hidden },
];
let LINE_NUMBERS: Named<bool>[2] = [Named { "absolute", false }, Named { "relative", true }];

// Whitespace and indent markers deserialize as a Rust char. A wide
// scalar is valid, while a cluster made of several scalars is not.
fn character(target: u8[..16]&, access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(target); },
        Set => {
            if value.len == 0 || value.len > 4 { return false; }
            let ch, after = hx::decode_char(value, 0);
            if after != value.len || (ch == 0xfffd && after == 1) { return false; }
            target.clear();
            target.append(value);
        },
    }
    true
}

fn rulers(v: Options&, data: u8[>..]&, access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => {
            let bytes = layout_value(v.layout, data, LAYOUT_RULERS, bytes_of(v.rulers));
            out.push('[');
            for i in bytes.len/2 {
                if i > 0 { out.append(", "); }
                format(out, binary::u16le(bytes, 2*i));
            }
            out.push(']');
        },
        Set => {
            var columns: u16[>..] = [];
            if !ruler_values(value, columns) { return false; }
            v.ruler = 0;
            v.ruler_language = -1;
            v.rulers.clear();
            let fits = columns.len <= v.rulers.cap;
            if fits { v.rulers.append(columns); }
            replace_layout(v.layout, data, LAYOUT_RULERS, if fits { "" } else { bytes_of(columns) });
        },
    }
    true
}

fn whitespace(v: Options&, access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(if v.whitespace { "all" } else { "none" }); },
        Set => {
            if value != "all" && value != "none" { return false; }
            v.whitespace = value == "all";
        },
    }
    true
}

fn whitespace_kind(v: Options&, at: i64, access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    match access {
        Get => { out.append(if show_whitespace(v, at) { "all" } else { "none" }); },
        Set => {
            if value != "all" && value != "none" { return false; }
            v.render_whitespace[at] = if value == "all" { 1 } else { 0 };
        },
    }
    true
}

// Variable length values are in data.
fn view_option(v: Options&, data: u8[>..]&, setting: Setting, access: Access, value: const u8[:], out: u8[>..]&) -> bool {
    let status .= v.status;
    let diagnostics .= v.diagnostics;
    match setting {
        StatuslineLeft => layout_list(v.layout, data, LAYOUT_LEFT, status.left, STATUS_ELEMENTS, access, value, out),
        StatuslineCenter => layout_list(v.layout, data, LAYOUT_CENTER, status.center, STATUS_ELEMENTS, access, value,
                                        out),
        StatuslineRight => layout_list(v.layout, data, LAYOUT_RIGHT, status.right, STATUS_ELEMENTS, access, value, out),
        StatuslineDiagnostics => layout_list(v.layout, data, LAYOUT_DIAGNOSTICS, status.diagnostics, STATUS_SEVERITIES, access, value, out),
        StatuslineWorkspaceDiagnostics =>
            layout_list(v.layout, data, LAYOUT_WORKSPACE, status.workspace_diagnostics, STATUS_SEVERITIES, access,
                        value, out),
        StatuslineSeparator => layout_text(v.layout, data, LAYOUT_SEPARATOR, status.separator, access, value, out),
        StatuslineModeNormal => layout_text(v.layout, data, LAYOUT_NORMAL, status.normal, access, value, out),
        StatuslineModeInsert => layout_text(v.layout, data, LAYOUT_INSERT, status.insert, access, value, out),
        StatuslineModeSelect => layout_text(v.layout, data, LAYOUT_SELECT, status.select, access, value, out),
        GuttersLayout => {
            if !layout_list(v.layout, data, LAYOUT_GUTTERS, v.gutters, GUTTERS, access, value, out) { return false; }
            if access != Access.Get { v.line_numbers = true; }
            return true;
        },
        Rulers => rulers(v, data, access, value, out),
        SoftWrapWrapIndicator => layout_text(v.layout, data, LAYOUT_MARKER, v.wrap_indicator, access, value, out),
        SoftWrapEnable => flag(v.soft_wrap, access, value, out),
        SoftWrapWrapAtTextWidth => flag(v.wrap_at_text_width, access, value, out),
        SoftWrapMaxWrap => integer(v.max_wrap, access, value, out, 0, 65535),
        SoftWrapMaxIndentRetain => integer(v.max_indent_retain, access, value, out, 0, 65535),
        EndOfLineDiagnostics => choice(diagnostics.end_of_line, DIAGNOSTIC_FILTERS, access, value, out),
        InlineDiagnosticsCursorLine => choice(diagnostics.cursor_line, DIAGNOSTIC_FILTERS, access, value, out),
        InlineDiagnosticsOtherLines => choice(diagnostics.other_lines, DIAGNOSTIC_FILTERS, access, value, out),
        InlineDiagnosticsMinDiagnosticWidth => integer(diagnostics.min_diagnostic_width, access, value, out, 0, 65535),
        InlineDiagnosticsPrefixLen => integer(diagnostics.prefix_len, access, value, out, 0, 65535),
        InlineDiagnosticsMaxWrap => integer(diagnostics.max_wrap, access, value, out, 0, 65535),
        WhitespaceRender => {
            if !whitespace(v, access, value, out) { return false; }
            if access != Access.Get { for &shown in v.render_whitespace { shown = -1; } }
            return true;
        },
        WhitespaceRenderDefault => whitespace(v, access, value, out),
        WhitespaceRenderOne kind => whitespace_kind(v, kind.at, access, value, out),
        WhitespaceCharacter kind => character(v.whitespace_characters[kind.at], access, value, out),
        IndentGuidesRender => flag(v.indent_guides, access, value, out),
        IndentGuidesCharacter => character(v.indent_character, access, value, out),
        IndentGuidesSkipLevels => integer(v.indent_skip_levels, access, value, out, 0, 255),
        CursorSmearEnabled => flag(v.cursor_smear, access, value, out),
        CursorSmearMaxDistance => integer(v.smear_max_distance, access, value, out, 0, 65535),
        CursorSmearFrameRate => integer(v.smear_frame_rate, access, value, out, 0, 65535),
        CursorShapeInsert => choice(v.cursor_insert, CURSOR_SHAPES, access, value, out),
        CursorShapeNormal => choice(v.cursor_normal, CURSOR_SHAPES, access, value, out),
        CursorShapeSelect => choice(v.cursor_select, CURSOR_SHAPES, access, value, out),
        LineNumber => choice(v.relative, LINE_NUMBERS, access, value, out),
        Cursorline => flag(v.cursorline, access, value, out),
        Cursorcolumn => flag(v.cursorcolumn, access, value, out),
        ColorModes => flag(v.color_modes, access, value, out),
        TrueColor => flag(v.true_color, access, value, out),
        Undercurl => flag(v.undercurl, access, value, out),
        RainbowBrackets => flag(v.rainbow_brackets, access, value, out),
        LspDisplayColorValues => flag(v.color_values, access, value, out),
        LspDisplayColorSwatches => flag(v.color_swatches, access, value, out),
        Bufferline => choice(v.bufferline, BUFFERLINES, access, value, out),
        PopupBorder => choice(v.popup_border, POPUP_BORDERS, access, value, out),
        KittyKeyboardProtocol => choice(v.kitty_keyboard_protocol, KEYBOARD_PROTOCOLS, access, value, out),
        _ => false,
    }
}
