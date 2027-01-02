// The options of helix-view/src/editor.rs that change how a view is drawn.
// Values are read and written as the text of a command or a config file.
namespace tui;
import std;
import stdx.named;
import binary;
import core.chars;
import view.graphics;
import view.layout_options;
import view.setting_names;

// Reads a setting as text, or writes it.
enum Access { Get { out: u8[>..]& }, Set { value: const u8[:] } }

// Goose cannot tell that VALUE is no part of TARGET, so copy it first.
fn replace_value(target: u8[>..]&, value: const u8[:]) {
    var fresh: u8[>..] = [];
    fresh.append(value);
    target.clear();
    target.append(fresh);
}

fn setting_row(name: const u8[:]) -> NamedSetting {
    for row in SETTINGS { if row.name == name { return row; } }
    for row in MORE_SETTINGS { if row.name == name { return row; } }
    NamedSetting { name, Setting.Unknown, false }
}

fn setting_named(name: const u8[:]) -> Setting { setting_row(name).setting }

fn flag(target: bool&, access: Access) -> bool {
    match access {
        Get to => { to.out.append(if target { "true" } else { "false" }); },
        Set from => {
            if from.value != "true" && from.value != "false" { return false; }
            target = from.value == "true";
        },
    }
    true
}

fn integer(target: i64&, access: Access, lo: i64, hi: i64) -> bool {
    match access {
        Get to => { format(to.out, target); },
        Set from => {
            let n, ok = parse_int(from.value);
            if !ok || n < lo || n > hi { return false; }
            target = n;
        },
    }
    true
}

// One of the values that have a name.
fn choice<T>(target: T&, known: const Named<T>[:], access: Access) -> bool {
    match access {
        Get to => { for item in known { if item.value == target { to.out.append(item.name); } } },
        Set from => {
            let chosen, valid = known.named(from.value);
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
fn character(target: u8[..16]&, access: Access) -> bool {
    match access {
        Get to => { to.out.append(target); },
        Set from => {
            if from.value.len == 0 || from.value.len > 4 { return false; }
            let ch, after = hx::decode_char(from.value, 0);
            if after != from.value.len || (ch == 0xfffd && after == 1) { return false; }
            target.clear();
            target.append(from.value);
        },
    }
    true
}

fn rulers(v: Options&, data: u8[>..]&, access: Access) -> bool {
    match access {
        Get to => {
            let bytes = layout_value(v.layout, data, LAYOUT_RULERS, bytes_of(v.rulers));
            to.out.push('[');
            for i in bytes.len/2 {
                if i > 0 { to.out.append(", "); }
                format(to.out, binary::u16le(bytes, 2*i));
            }
            to.out.push(']');
        },
        Set from => {
            var columns: u16[>..] = [];
            if !ruler_values(from.value, columns) { return false; }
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

fn whitespace(v: Options&, access: Access) -> bool {
    match access {
        Get to => { to.out.append(if v.whitespace { "all" } else { "none" }); },
        Set from => {
            if from.value != "all" && from.value != "none" { return false; }
            v.whitespace = from.value == "all";
        },
    }
    true
}

fn whitespace_kind(v: Options&, at: i64, access: Access) -> bool {
    match access {
        Get to => { to.out.append(if show_whitespace(v, at) { "all" } else { "none" }); },
        Set from => {
            if from.value != "all" && from.value != "none" { return false; }
            v.render_whitespace[at] = if from.value == "all" { 1 } else { 0 };
        },
    }
    true
}

// Variable length values are in data.
fn view_option(v: Options&, data: u8[>..]&, setting: Setting, access: Access) -> bool {
    let status .= v.status;
    let diagnostics .= v.diagnostics;
    match setting {
        StatuslineLeft => layout_list(v.layout, data, LAYOUT_LEFT, status.left, STATUS_ELEMENTS, access),
        StatuslineCenter => layout_list(v.layout, data, LAYOUT_CENTER, status.center, STATUS_ELEMENTS, access),
        StatuslineRight => layout_list(v.layout, data, LAYOUT_RIGHT, status.right, STATUS_ELEMENTS, access),
        StatuslineDiagnostics => layout_list(v.layout, data, LAYOUT_DIAGNOSTICS, status.diagnostics, STATUS_SEVERITIES, access),
        StatuslineWorkspaceDiagnostics =>
            layout_list(v.layout, data, LAYOUT_WORKSPACE, status.workspace_diagnostics, STATUS_SEVERITIES, access),
        StatuslineSeparator => layout_text(v.layout, data, LAYOUT_SEPARATOR, status.separator, access),
        StatuslineModeNormal => layout_text(v.layout, data, LAYOUT_NORMAL, status.normal, access),
        StatuslineModeInsert => layout_text(v.layout, data, LAYOUT_INSERT, status.insert, access),
        StatuslineModeSelect => layout_text(v.layout, data, LAYOUT_SELECT, status.select, access),
        GuttersLayout => layout_list(v.layout, data, LAYOUT_GUTTERS, v.gutters, GUTTERS, access),
        Rulers => rulers(v, data, access),
        SoftWrapWrapIndicator => layout_text(v.layout, data, LAYOUT_MARKER, v.wrap_indicator, access),
        SoftWrapEnable => flag(v.soft_wrap, access),
        SoftWrapWrapAtTextWidth => flag(v.wrap_at_text_width, access),
        SoftWrapMaxWrap => integer(v.max_wrap, access, 0, 65535),
        SoftWrapMaxIndentRetain => integer(v.max_indent_retain, access, 0, 65535),
        EndOfLineDiagnostics => choice(diagnostics.end_of_line, DIAGNOSTIC_FILTERS, access),
        InlineDiagnosticsCursorLine => choice(diagnostics.cursor_line, DIAGNOSTIC_FILTERS, access),
        InlineDiagnosticsOtherLines => choice(diagnostics.other_lines, DIAGNOSTIC_FILTERS, access),
        InlineDiagnosticsMinDiagnosticWidth => integer(diagnostics.min_diagnostic_width, access, 0, 65535),
        InlineDiagnosticsPrefixLen => integer(diagnostics.prefix_len, access, 0, 65535),
        InlineDiagnosticsMaxWrap => integer(diagnostics.max_wrap, access, 0, 65535),
        WhitespaceRender => {
            if !whitespace(v, access) { return false; }
            match access { Get => {}, Set => { for &shown in v.render_whitespace { shown = -1; } }, }
            return true;
        },
        WhitespaceRenderDefault => whitespace(v, access),
        WhitespaceRenderOne kind => whitespace_kind(v, kind.at, access),
        WhitespaceCharacter kind => character(v.whitespace_characters[kind.at], access),
        IndentGuidesRender => flag(v.indent_guides, access),
        IndentGuidesCharacter => character(v.indent_character, access),
        IndentGuidesSkipLevels => integer(v.indent_skip_levels, access, 0, 255),
        CursorSmearEnabled => flag(v.cursor_smear, access),
        CursorSmearMaxDistance => integer(v.smear_max_distance, access, 0, 65535),
        CursorSmearFrameRate => integer(v.smear_frame_rate, access, 0, 65535),
        CursorShapeInsert => choice(v.cursor_insert, CURSOR_SHAPES, access),
        CursorShapeNormal => choice(v.cursor_normal, CURSOR_SHAPES, access),
        CursorShapeSelect => choice(v.cursor_select, CURSOR_SHAPES, access),
        LineNumber => choice(v.relative, LINE_NUMBERS, access),
        Cursorline => flag(v.cursorline, access),
        Cursorcolumn => flag(v.cursorcolumn, access),
        ColorModes => flag(v.color_modes, access),
        TrueColor => flag(v.true_color, access),
        Undercurl => flag(v.undercurl, access),
        RainbowBrackets => flag(v.rainbow_brackets, access),
        LspDisplayColorValues => flag(v.color_values, access),
        LspDisplayColorSwatches => flag(v.color_swatches, access),
        Bufferline => choice(v.bufferline, BUFFERLINES, access),
        PopupBorder => choice(v.popup_border, POPUP_BORDERS, access),
        KittyKeyboardProtocol => choice(v.kitty_keyboard_protocol, KEYBOARD_PROTOCOLS, access),
        _ => false,
    }
}
