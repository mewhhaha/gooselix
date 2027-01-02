// Port of helix-view/src/graphics.rs. All coordinates are terminal cells.
// Rectangles are half-open. An empty intersection is a valid drawing area.
namespace tui;
import stdx.named;
import std;
import loader.toml;
import binary;
import view.layout_options;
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

fn from_hex(s: const u8[:]) -> i32 {
    if (s.len != 4 && s.len != 7) || s[0] != '#' { return INHERIT; }
    var color = 0;
    for i in 1..s.len {
        let n = nibble(s[i]);
        if n < 0 { return INHERIT; }
        color = if s.len == 4 { color * 256 + n * 17 } else { color * 16 + n };
    }
    color as i32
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
    fg: i32 = INHERIT,
    bg: i32 = INHERIT,
    underline_color: i32 = INHERIT,
    underline: i32 = -1,
    add: i16 = 0,
    sub: i16 = 0,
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

enum CursorShape { Hidden, Block, Underline, Bar }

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

struct SelectionLength { first: i64 = 0, past: i64 = 0, count: i64 = 0 }

struct LineCache {
    selection: SelectionLength = SelectionLength {},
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
    syntax_language: i64 = AUTO_LANGUAGE,
    syntax_state: LexicalState = LexicalState {},
}

struct MarkerWidth { fixed: i64 = -1, first_tab: i64 = -1 }

// ViewPosition.anchor is a source position. Keep the byte even if a
// temporary change of wrap settings puts it partway through a new row.
struct WrapGeometry {
    width: i64 = 0, tab: i64 = 0, retained: i64 = 0, marker: u8[..64] = "", word: i64 = 0,
    long_marker: MarkerWidth = MarkerWidth {},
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

enum StatusElement {
    Mode, Spinner, FileBaseName, FileName, FileAbsolutePath, FileModificationIndicator,
    ReadOnlyIndicator, FileEncoding, FileLineEnding, FileIndentStyle, FileType, Diagnostics,
    WorkspaceDiagnostics, Selections, PrimarySelectionLength, Position, Separator,
    PositionPercentage, TotalLineNumbers, Spacer, VersionControl, Register,
    CurrentWorkingDirectory, CodeActionHint,
}

// Lists of elements are kept as places in these tables, one byte each, so
// that the options of a view stay small and need no allocation.
let STATUS_ELEMENTS: Named<StatusElement>[24] = [
    Named { "mode", StatusElement.Mode },
    Named { "spinner", StatusElement.Spinner },
    Named { "file-base-name", StatusElement.FileBaseName },
    Named { "file-name", StatusElement.FileName },
    Named { "file-absolute-path", StatusElement.FileAbsolutePath },
    Named { "file-modification-indicator", StatusElement.FileModificationIndicator },
    Named { "read-only-indicator", StatusElement.ReadOnlyIndicator },
    Named { "file-encoding", StatusElement.FileEncoding },
    Named { "file-line-ending", StatusElement.FileLineEnding },
    Named { "file-indent-style", StatusElement.FileIndentStyle },
    Named { "file-type", StatusElement.FileType },
    Named { "diagnostics", StatusElement.Diagnostics },
    Named { "workspace-diagnostics", StatusElement.WorkspaceDiagnostics },
    Named { "selections", StatusElement.Selections },
    Named { "primary-selection-length", StatusElement.PrimarySelectionLength },
    Named { "position", StatusElement.Position },
    Named { "separator", StatusElement.Separator },
    Named { "position-percentage", StatusElement.PositionPercentage },
    Named { "total-line-numbers", StatusElement.TotalLineNumbers },
    Named { "spacer", StatusElement.Spacer },
    Named { "version-control", StatusElement.VersionControl },
    Named { "register", StatusElement.Register },
    Named { "current-working-directory", StatusElement.CurrentWorkingDirectory },
    Named { "code-action-hint", StatusElement.CodeActionHint },
];
let STATUS_SEVERITIES: Named<i64>[4] = [Named { "error", 0 }, Named { "warning", 1 }, Named { "info", 2 }, Named { "hint", 3 }];

struct StatusConfig {
    left: u8[..64] = [0, 1, 3, 6, 5],
    center: u8[..64] = [],
    right: u8[..64] = [11, 13, 21, 15, 7],
    separator: u8[..64] = "│",
    normal: u8[..64] = "NOR",
    insert: u8[..64] = "INS",
    select: u8[..64] = "SEL",
    diagnostics: u8[..64] = [1, 0],
    workspace_diagnostics: u8[..64] = [1, 0],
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

enum Gutter { Diagnostics, Spacer, LineNumbers, Diff, CodeActionHint }
let GUTTERS: Named<Gutter>[5] = [
    Named { "diagnostics", Gutter.Diagnostics }, Named { "spacer", Gutter.Spacer },
    Named { "line-numbers", Gutter.LineNumbers }, Named { "diff", Gutter.Diff },
    Named { "code-action-hint", Gutter.CodeActionHint },
];
let WHITESPACE_NAMES: const u8[:][6] = ["space", "nbsp", "nnbsp", "tab", "newline", "tabpad"];

struct AdaptiveTheme {
    dark: u8[..256] = "",
    light: u8[..256] = "",
    fallback: u8[..256] = "",
}

// A nonnegative ID indexes the loaded syntax configuration. -1 is
// explicitly plain text. Only unconfigured previews need detection.
const AUTO_LANGUAGE = -2;
const GOOSE_LANGUAGE = -3;
const PICKER_LANGUAGE = -4; // Highlight spans from a preview worker.

enum KeyboardProtocol { Auto, Disabled, Enabled }
enum PopupBorder { None, All, Popup, Menu }
enum Bufferline { Never, Multiple, Always }

struct Options {
    layout: Layout = Layout {},
    ruler_language: i64 = -1,
    true_color: bool = false,
    undercurl: bool = false,
    kitty_keyboard_protocol: KeyboardProtocol = KeyboardProtocol.Auto,
    popup_border: PopupBorder = PopupBorder.None,
    bufferline: Bufferline = Bufferline.Never,
    adaptive: AdaptiveTheme = AdaptiveTheme {},
    tab_width: i64 = 4,
    scrolloff: i64 = 5,
    line_numbers: bool = true,
    gutters: u8[..64] = [0, 1, 2, 1, 3],
    min_line_width: i64 = 3,
    relative: bool = false,
    cursorline: bool = false,
    cursorcolumn: bool = false,
    color_modes: bool = false,
    cursor_normal: CursorShape = CursorShape.Block,
    cursor_insert: CursorShape = CursorShape.Block,
    cursor_select: CursorShape = CursorShape.Block,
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
    marker_language: i64 = -1,
    long_marker: MarkerWidth = MarkerWidth {},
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
    whitespace_characters: u8[..16][6] = ["·", "⍽", "␣", "→", "⏎", " "],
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
    language: i64 = AUTO_LANGUAGE,
    revision: i64 = -1,
    // Bytes of the document after the text that is given with these options,
    // and whether its last line is empty.
    unseen: i64 = 0,
    last_empty: bool = false,
    rainbow_brackets: bool = false,
    register: i64 = 0,
    follow_cursor: bool = true,
}

fn show_whitespace(v: const Options&, index: i64) -> bool {
    let val = v.render_whitespace[index];
    if val < 0 { v.whitespace } else { val == 1 }
}
