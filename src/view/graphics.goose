// Port of helix-view/src/graphics.rs. All coordinates are terminal cells.
// Rectangles are half-open. An empty intersection is a valid drawing area.
namespace tui;
import std;
import loader.toml;
import core.chars;
import core.graphemes;

struct Rect {
    x: i64 = 0,
    y: i64 = 0,
    width: i64 = 0,
    height: i64 = 0,
}

struct Margin { horizontal: i64 = 0, vertical: i64 = 0 }

fn rect(x: i64, y: i64, width: i64, height: i64) -> Rect {
    Rect { x: x, y: y, width: max(0, width), height: max(0, height) }
}

// The last terminal row belongs to the prompt, messages and pending keys.
fn screen(cols: i64, rows: i64) -> Rect { rect(0, 0, cols, rows - 1) }
fn area(r: Rect) -> i64 { r.width * r.height }
fn right(r: Rect) -> i64 { r.x + r.width }
fn bottom(r: Rect) -> i64 { r.y + r.height }
fn inside(r: Rect, x: i64, y: i64) -> bool {
    x >= r.x && x < right(r) && y >= r.y && y < bottom(r)
}

fn clip_left(r: Rect, amount: i64) -> Rect {
    let n = clamp(amount, 0, r.width);
    rect(r.x + n, r.y, r.width - n, r.height)
}

fn clip_top(r: Rect, amount: i64) -> Rect {
    let n = clamp(amount, 0, r.height);
    rect(r.x, r.y + n, r.width, r.height - n)
}

fn clip_right(r: Rect, amount: i64) -> Rect {
    rect(r.x, r.y, r.width - max(0, amount), r.height)
}

fn clip_bottom(r: Rect, amount: i64) -> Rect {
    rect(r.x, r.y, r.width, r.height - max(0, amount))
}

fn inner(r: Rect, m: Margin) -> Rect {
    if r.width < 2 * m.horizontal || r.height < 2 * m.vertical { return Rect {}; }
    rect(r.x + m.horizontal, r.y + m.vertical,
        r.width - 2 * m.horizontal, r.height - 2 * m.vertical)
}

fn intersection(a: Rect, b: Rect) -> Rect {
    let x = max(a.x, b.x);
    let y = max(a.y, b.y);
    rect(x, y, min(right(a), right(b)) - x, min(bottom(a), bottom(b)) - y)
}

fn union(a: Rect, b: Rect) -> Rect {
    let x = min(a.x, b.x);
    let y = min(a.y, b.y);
    rect(x, y, max(right(a), right(b)) - x, max(bottom(a), bottom(b)) - y)
}

fn intersects(a: Rect, b: Rect) -> bool {
    a.x < right(b) && b.x < right(a) && a.y < bottom(b) && b.y < bottom(a)
}

// Colors are either inherited, reset to the terminal default, RGB, or ANSI
// palette indices. Explicit reset must be distinct from an absent color.
let INHERIT = -2;
let RESET = -1;
let INDEXED = 0x1000000;

fn nibble(b: u8) -> i64 {
    if 'a' <= b && b <= 'f' { return b - 'a' + 10; }
    if 'A' <= b && b <= 'F' { return b - 'A' + 10; }
    if '0' <= b && b <= '9' { return b - '0'; }
    -1
}

fn from_hex(s: const u8[:]) -> i64 {
    if (s.len != 4 && s.len != 7) || s[0] != '#' { return INHERIT; }
    var color = 0;
    for i in 1..s.len {
        let n = nibble(s[i]);
        if n < 0 { return INHERIT; }
        color = if s.len == 4 { color * 256 + n * 17 } else { color * 16 + n };
    }
    color
}

let BOLD = 1;
let DIM = 2;
let ITALIC = 4;
let SLOW_BLINK = 16;
let RAPID_BLINK = 32;
let REVERSED = 64;
let HIDDEN = 128;
let CROSSED_OUT = 256;

// Underline style is encoded as its SGR 4:n variant. Like colors, omission
// and explicit removal have distinct meanings.
struct Style {
    fg: i64 = INHERIT,
    bg: i64 = INHERIT,
    underline_color: i64 = INHERIT,
    underline: i64 = -1,
    add: i64 = 0,
    sub: i64 = 0,
}

fn patch(base: Style, overlay: Style) -> Style {
    var s = base;
    if overlay.fg != INHERIT { s.fg = overlay.fg; }
    if overlay.bg != INHERIT { s.bg = overlay.bg; }
    if overlay.underline_color != INHERIT { s.underline_color = overlay.underline_color; }
    if overlay.underline >= 0 { s.underline = overlay.underline; }
    s.add = (s.add & ~overlay.sub) | overlay.add;
    s.sub = (s.sub & ~overlay.add) | overlay.sub;
    s
}

fn base_style() -> Style {
    Style { fg: RESET, bg: RESET, underline_color: RESET, underline: 0, .. }
}

let BLOCK = 2;
let UNDERLINE = 4;
let BAR = 6;
let NO_CURSOR = 0;

fn cursor_kind(value: const u8[:]) -> i64 {
    if value == "bar" { return BAR; }
    if value == "underline" { return UNDERLINE; }
    if value == "hidden" { return NO_CURSOR; }
    BLOCK
}

// Per-view checkpoints are valid only for a particular document revision.
// A negative revision opts out when the caller has no stable version ID.
struct LexicalState {
    comment_depth: i64 = 0,
    quote: u8 = 0,
    triple: bool = false,
    bracket_depth: i64 = 0,
    in_tag: bool = false,
    fenced: bool = false,
}

struct ColumnCheckpoint {
    line: i64 = -1,
    byte: i64 = 0,
    column: i64 = 0,
    raw_column: i64 = 0,
    leading: bool = true,
}

struct LineCache {
    revision: i64 = -1,
    size: i64 = -1,
    lines: i64 = 0,
    row: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    cursor: i64 = 0,
    raw_column: i64 = 0,
    visual_column: i64 = 0,
    tab_width: i64 = 0,
    first_line: i64 = 0,
    first_byte: i64 = 0,
    horizontal: ColumnCheckpoint = ColumnCheckpoint {},
    syntax_generation: i64 = -1,
    syntax_start: i64 = 0,
    syntax_query: i64 = -2,
    syntax_state: LexicalState = LexicalState {},
}

// ViewPosition.anchor is a source position. Keep the byte even if a
// temporary change of wrap settings puts it partway through a new row.
struct WrapGeometry {
    width: i64 = 0, tab: i64 = 0, retained: i64 = 0, marker: u8[..64] = "", word: i64 = 0,
    hints: i64 = 0,
}
struct WrapAnchor {
    revision: i64 = -1, line: i64 = -1, part: i64 = 0, byte: i64 = 0,
    geometry: WrapGeometry = WrapGeometry {},
}

struct DiagnosticClock {
    view: i64 = -1,
    line: i64 = -1,
    due: i64 = -1,
    report: i64 = 0,
}

enum ViewRefresh { Automatic, Preserve, Ensure }

// top is a logical (zero-based) line, left is a display column.
// wrap_offset counts extra visual lines skipped within the top line.
struct Viewport {
    top: i64 = 0,
    left: i64 = 0,
    wrap_offset: i64 = 0,
    virtual_offset: i64 = 0,
    pending_anchor: i64 = -1,
    annotation_id: i64 = 0,
    diagnostic: DiagnosticClock = DiagnosticClock {},
    refresh: ViewRefresh = ViewRefresh.Automatic,
    width: i64 = 0,
    height: i64 = 0,
    gutter: i64 = 0,
    cache: LineCache = LineCache {},
    anchor: WrapAnchor = WrapAnchor {},
}

// Encoded element lists keep per-view options small and allocation-free.
// The names are the statusline keys from helix-view/src/editor.rs.
let STATUS_ELEMENTS: const u8[:][24] = [
    "mode","spinner","file-base-name","file-name","file-absolute-path",
    "file-modification-indicator","read-only-indicator","file-encoding","file-line-ending",
    "file-indent-style","file-type","diagnostics","workspace-diagnostics","selections",
    "primary-selection-length","position","separator","position-percentage","total-line-numbers",
    "spacer","version-control","register","current-working-directory","code-action-hint",
];
let STATUS_CODE_ACTION_HINT: u8 = 23;
let STATUS_SEVERITIES: const u8[:][4] = ["error","warning","info","hint"];

struct StatusConfig {
    left: u8[..64] = [0,1,3,6,5],
    center: u8[..64] = [],
    right: u8[..64] = [11,13,21,15,7],
    separator: u8[..64] = "│",
    normal: u8[..64] = "NOR",
    insert: u8[..64] = "INS",
    select: u8[..64] = "SEL",
    diagnostics: u8[..64] = [1,0],
    workspace_diagnostics: u8[..64] = [1,0],
}

// Filters use LSP severity numbers. Zero disables a filter and levels
// from one to four enable messages up through the requested severity.
struct InlineDiagnostics {
    cursor_line: i64 = 2,
    other_lines: i64 = 0,
    end_of_line: i64 = 4,
    min_diagnostic_width: i64 = 40,
    prefix_len: i64 = 1,
    max_wrap: i64 = 20,
    max_diagnostics: i64 = 10,
}

let GUTTER_NAMES: const u8[:][5] = ["diagnostics","spacer","line-numbers","diff","code-action-hint"];
let GUTTER_CODE_ACTION_HINT: u8 = 4;
let WHITESPACE_NAMES: const u8[:][6] = ["space","nbsp","nnbsp","tab","newline","tabpad"];

struct AdaptiveTheme {
    dark: u8[..256] = "",
    light: u8[..256] = "",
    fallback: u8[..256] = "",
}

struct Options {
    true_color: bool = false,
    undercurl: bool = false,
    kitty_keyboard_protocol: i64 = 0,
    popup_border: i64 = 0,
    bufferline: i64 = 0,
    adaptive: AdaptiveTheme = AdaptiveTheme {},
    tab_width: i64 = 4,
    scrolloff: i64 = 5,
    line_numbers: bool = true,
    gutters: u8[..64] = [0,1,2,1,3],
    min_line_width: i64 = 3,
    relative: bool = false,
    cursorline: bool = false,
    cursorcolumn: bool = false,
    color_modes: bool = false,
    cursor_normal: i64 = BLOCK,
    cursor_insert: i64 = BLOCK,
    cursor_select: i64 = BLOCK,
    cursor_smear: bool = false,
    cursor_identity: i64 = 0,
    diagnostic_view: i64 = -1,
    diagnostic_pause: bool = false,
    diagnostic_report: i64 = 0,
    smear_duration: i64 = 120,
    smear_frame_rate: i64 = 60,
    smear_max_distance: i64 = 40,
    cell_width: i64 = 0,
    cell_height: i64 = 0,
    soft_wrap: bool = false,
    wrap_at_text_width: bool = false,
    text_width: i64 = 80,
    wrap_indicator: u8[..64] = "↪ ",
    max_wrap: i64 = 20,
    max_indent_retain: i64 = 40,
    indent_guides: bool = false,
    indent_character: u8[..16] = "│",
    indent_skip_levels: i64 = 0,
    indent_width: i64 = 0,
    ruler: i64 = 0,
    rulers: u16[..64] = [],
    whitespace: bool = false,
    render_whitespace: i64[5] = [-1;5],
    whitespace_characters: u8[..16][6] = ["·","⍽","␣","→","⏎"," "],
    color_swatches: bool = true,
    color_values: bool = false,
    read_only: bool = false,
    branch: u8[..256] = "",
    encoding: u8[..64] = "utf-8",
    tabs: bool = false,
    crlf: bool = false,
    status: StatusConfig = StatusConfig {},
    diagnostics: InlineDiagnostics = InlineDiagnostics {},
    workspace_diagnostics: i64[4] = [0;4],
    code_action_hint: bool = false,
    spinner_ms: i64 = -1,
    syntax: bool = true,
    language: u8[..64] = "",
    revision: i64 = -1,
    rainbow_brackets: bool = false,
    register: i64 = 0,
    follow_cursor: bool = true,
}

fn status_list(dst: u8[..64]&, names: const u8[:][:], op: const u8[:],
               value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" {
        out.push('[');
        for id,i in dst {
            if i > 0 { out.append(", "); }
            format(out,"\"",names[id],"\"");
        }
        out.push(']');
        return true;
    }
    if op != "set" { return false; }
    var decoded: u8[>..] = [];
    if starts_with(trim(value),"[") {
        if !toml::array(value,decoded,',') { return false; }
    } else { decoded.append(value); }
    var items: u8[..64] = [];
    if decoded.len > 0 {
        var first = 0;
        for at in decoded.len + 1 {
            if at < decoded.len && decoded[at] != ',' { continue; }
            let item = decoded[first..at];
            first = at+1;
            var id = -1;
            for name,i in names { if trim(item) == name { id = i; break; } }
            if id < 0 || items.len == items.cap { return false; }
            items.push(id as u8);
        }
    }
    dst = items;
    true
}

fn status_text(dst: u8[..64]&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" { out.append(dst); return true; }
    if op != "set" || value.len > dst.cap { return false; }
    dst.clear();
    dst.append(value);
    true
}

fn status_option(v: Options&, name: const u8[:], op: const u8[:],
                 value: const u8[:], out: u8[>..]&) -> bool {
    let c .= v.status;
    if name == "statusline.left" { return status_list(c.left,STATUS_ELEMENTS,op,value,out); }
    if name == "statusline.center" { return status_list(c.center,STATUS_ELEMENTS,op,value,out); }
    if name == "statusline.right" { return status_list(c.right,STATUS_ELEMENTS,op,value,out); }
    if name == "statusline.diagnostics" { return status_list(c.diagnostics,STATUS_SEVERITIES,op,value,out); }
    if name == "statusline.workspace-diagnostics" {
        return status_list(c.workspace_diagnostics,STATUS_SEVERITIES,op,value,out);
    }
    if name == "statusline.separator" { return status_text(c.separator,op,value,out); }
    if name == "statusline.mode.normal" { return status_text(c.normal,op,value,out); }
    if name == "statusline.mode.insert" { return status_text(c.insert,op,value,out); }
    if name == "statusline.mode.select" { return status_text(c.select,op,value,out); }
    false
}

fn diagnostic_filter(dst: i64&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    let filters = ["disable","error","warning","info","hint"];
    if op == "get" { out.append(filters[clamp(dst+0,0,4)]); return true; }
    if op != "set" { return false; }
    for filter,i in filters { if filter == value { dst = i; return true; } }
    false
}

fn diagnostic_number(dst: i64&, op: const u8[:], value: const u8[:], out: u8[>..]&, limit: i64 = 65535) -> bool {
    if op == "get" { format(out,dst); return true; }
    let n,ok = parse_int(value);
    if op != "set" || !ok || n < 0 || n > limit { return false; }
    dst = n;
    true
}

fn diagnostic_option(v: Options&, name: const u8[:], op: const u8[:],
                     value: const u8[:], out: u8[>..]&) -> bool {
    let d .= v.diagnostics;
    if name == "end-of-line-diagnostics" { return diagnostic_filter(d.end_of_line,op,value,out); }
    if !starts_with(name,"inline-diagnostics.") { return false; }
    let key = name[19..];
    if key == "cursor-line" { return diagnostic_filter(d.cursor_line,op,value,out); }
    if key == "other-lines" { return diagnostic_filter(d.other_lines,op,value,out); }
    if key == "min-diagnostic-width" { return diagnostic_number(d.min_diagnostic_width,op,value,out); }
    if key == "prefix-len" { return diagnostic_number(d.prefix_len,op,value,out); }
    if key == "max-wrap" { return diagnostic_number(d.max_wrap,op,value,out); }
    if key == "max-diagnostics" { return diagnostic_number(d.max_diagnostics,op,value,out,2147483647); }
    false
}

fn display_character(dst: u8[..16]&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" { out.append(dst); return true; }
    // Whitespace and indent markers deserialize as a Rust char. A wide
    // scalar is valid, while a cluster made of several scalars is not.
    if op != "set" || value.len == 0 || value.len > 4 { return false; }
    let ch, after = hx::decode_char(value,0);
    if after != value.len || (ch == 0xfffd && after == 1) { return false; }
    dst.clear();
    dst.append(value);
    true
}

fn show_whitespace(v: const Options&, index: i64) -> bool {
    let val = v.render_whitespace[index];
    if val < 0 { v.whitespace } else { val == 1 }
}

fn display_rulers(v: Options&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" {
        out.push('[');
        for n,i in v.rulers {
            if i > 0 { out.append(", "); }
            format(out,n);
        }
        out.push(']');
        return true;
    }
    if op != "set" { return false; }
    var decoded: u8[>..] = [];
    if starts_with(trim(value),"[") {
        if !toml::array(value,decoded,',') { return false; }
    } else { decoded.append(value); }
    var columns: u16[..64] = [];
    var first = 0;
    for at in decoded.len+1 {
        if at < decoded.len && decoded[at] != ',' { continue; }
        let item = trim(decoded[first..at]);
        first = at+1;
        if item.len == 0 { continue; }
        let n,ok = parse_int(item);
        if !ok || n < 0 || n > 65535 || columns.len == columns.cap { return false; }
        columns.push(n as u16);
    }
    v.ruler = 0;
    v.rulers = columns;
    true
}

fn display_whitespace(v: Options&, name: const u8[:], op: const u8[:],
                      value: const u8[:], out: u8[>..]&) -> bool {
    if name == "whitespace.render" || name == "whitespace.render.default" {
        if op == "get" { out.append(if v.whitespace { "all" } else { "none" }); return true; }
        if op == "toggle" { v.whitespace = !v.whitespace; }
        else if op == "set" && starts_with(trim(value),"{") {
            var settings: i64[5] = [-1;5];
            var fallback = false;
            for i in 6 {
                let key = if i == 5 { "default" } else { WHITESPACE_NAMES[i] };
                let raw = toml::field(value,key);
                if raw.len == 0 { continue; }
                var item: u8[>..] = [];
                if !toml::decode(raw,item) || (item != "all" && item != "none") { return false; }
                if i == 5 { fallback = item == "all"; }
                else { settings[i] = if item == "all" { 1 } else { 0 }; }
            }
            v.whitespace = fallback;
            v.render_whitespace = settings;
            return true;
        } else if op == "set" && (value == "all" || value == "none") { v.whitespace = value == "all"; }
        else { return false; }
        if name == "whitespace.render" { for &n in v.render_whitespace { n = -1; } }
        return true;
    }
    if starts_with(name,"whitespace.characters.") {
        for key,i in WHITESPACE_NAMES {
            if key == name[22..] { return display_character(v.whitespace_characters[i],op,value,out); }
        }
    }
    if starts_with(name,"whitespace.render.") {
        for key,i in WHITESPACE_NAMES {
            if key != name[18..] || i == 5 { continue; }
            let show = show_whitespace(v,i);
            if op == "get" { out.append(if show { "all" } else { "none" }); }
            else if op == "toggle" { v.render_whitespace[i] = if show { 0 } else { 1 }; }
            else if op == "set" && (value == "all" || value == "none") {
                v.render_whitespace[i] = if value == "all" { 1 } else { 0 };
            } else { return false; }
            return true;
        }
    }
    false
}

fn display_flag(dst: bool&, op: const u8[:], value: const u8[:], out: u8[>..]&) -> bool {
    if op == "get" { out.append(if dst { "true" } else { "false" }); }
    else if op == "toggle" { dst = !dst; }
    else if op == "set" && (value == "true" || value == "false") { dst = value == "true"; }
    else { return false; }
    true
}

let BUFFERLINES: const u8[:][3] = ["never","multiple","always"];
let POPUP_BORDERS: const u8[:][4] = ["none","all","popup","menu"];
let KEYBOARD_MODES: const u8[:][3] = ["auto","disabled","enabled"];

fn display_option(v: Options&, name: const u8[:], op: const u8[:],
                  value: const u8[:], out: u8[>..]&) -> bool {
    if name == "true-color" { return display_flag(v.true_color,op,value,out); }
    if name == "undercurl" { return display_flag(v.undercurl,op,value,out); }
    if name == "bufferline" {
        if op == "get" { out.append(BUFFERLINES[v.bufferline]); return true; }
        if op == "set" {
            for mode,i in BUFFERLINES {
                if mode == value { v.bufferline = i; return true; }
            }
        }
        return false;
    }
    if name == "popup-border" {
        if op == "get" { out.append(POPUP_BORDERS[v.popup_border]); return true; }
        if op == "set" {
            for mode,i in POPUP_BORDERS {
                if mode == value { v.popup_border = i; return true; }
            }
        }
        return false;
    }
    if name == "kitty-keyboard-protocol" {
        if op == "get" { out.append(KEYBOARD_MODES[v.kitty_keyboard_protocol]); return true; }
        if op == "set" {
            for mode,i in KEYBOARD_MODES {
                if mode == value { v.kitty_keyboard_protocol = i; return true; }
            }
        }
        return false;
    }
    if name == "gutters" || name == "gutters.layout" {
        if !status_list(v.gutters,GUTTER_NAMES,op,value,out) { return false; }
        if op == "set" { v.line_numbers = true; }
        return true;
    }
    if name == "rulers" { return display_rulers(v,op,value,out); }
    if starts_with(name,"whitespace.") { return display_whitespace(v,name,op,value,out); }
    if name == "indent-guides.character" { return display_character(v.indent_character,op,value,out); }
    if name == "indent-guides.skip-levels" { return diagnostic_number(v.indent_skip_levels,op,value,out,255); }
    if name == "soft-wrap.wrap-indicator" { return status_text(v.wrap_indicator,op,value,out); }
    if name == "soft-wrap.wrap-at-text-width" {
        return display_flag(v.wrap_at_text_width,op,value,out);
    }
    false
}
