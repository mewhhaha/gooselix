// Port of helix-term/src/ui/prompt.rs. Both the picker input and the
// command line scroll by whole graphemes and leave one cell for the caret.
namespace tui;
import std;
import core.chars;
import core.graphemes;
import core.syntax.highlighter;
import loader.walk;
import term.ui.line;
import term.ui.text_decorations;
import tui.text;
import tui.buffer;
import tui.widgets.borders;
import tui.widgets.paragraph;
import term.ui.text;

// A legacy editing boundary can lie inside an extended grapheme. Keep
// that editing position but put the terminal caret on its leading cell.
struct InputWindow {
    start: i64, end: i64, column: i64,
    elide_left: bool, elide_right: bool,
}

fn display_grapheme(cell: const u8[:]) -> const u8[:] {
    if cell == "\t" { return "    "; }
    if cell == "\r" || cell == "\n" || cell == "\r\n" { return "↵"; }
    // A control character is always its own cluster except for CRLF.
    let ch = hx::char_at(cell, 0);
    if ch < 32 || (ch >= 127 && ch < 160) { return "�"; }
    return cell;
}

fn prompt_width(cell: const u8[:]) -> i64 {
    let glyph = display_grapheme(cell);
    if glyph.len == 1 { return 1; }
    return hx::unicode_span_width(glyph, 0, glyph.len);
}

fn input_window(text: const u8[:], cursor: i64, width: i64) -> InputWindow {
    let caret = hx::floor_grapheme(text, cursor);
    let at = hx::next_grapheme(text, caret, true);
    let caret_width = if caret == text.len { 1 } else { max(1, prompt_width(text[caret..at])) };
    let budget = max(0, width-caret_width);
    var first = caret;
    var before = 0;
    while first > 0 {
        let start = hx::prev_grapheme(text, first, true);
        let next_width = before+prompt_width(text[start..first]);
        let marker = if start > 0 && budget > 0 { 1 } else { 0 };
        if next_width+marker > budget { break; }
        before = next_width;
        first = start;
    }
    let left = first > 0 && budget > 0;
    let column = if left { before+1 } else { before };
    var remaining = width-column;
    var end = caret;
    while end < text.len {
        let after = hx::next_grapheme(text, end, true);
        let used = prompt_width(text[end..after]);
        // Reserve a final ellipsis only after the caret grapheme fits.
        if used > remaining || (used == remaining && end > caret && after < text.len) { break; }
        remaining -= used;
        end = after;
    }
    return InputWindow { start:first, end:end, column:column,
                         elide_left:left, elide_right:end < text.len && remaining > 0 };
}

// Parse the full regex so a clipped token retains its syntax context.
// Only keep overlapping highlights for drawing the visible substring.
fn prompt_highlights(f: const Frame&, text: const u8[:], window: InputWindow,
                     spans: Highlight[>..]&) -> bool {
    var marks: ts::Mark[>..] = [];
    if protocol.uncolored || !ts::highlights("regex", text, window.start, window.end, -1, 0, marks) { return false; }
    for &m, i in marks {
        spans.push(Highlight { start:m.start, end:m.end, style:get_style(f.theme, m.name), order:i });
    }
    sort(spans) { a, b => a.start < b.start };
    return true;
}

fn prompt_line(f: Frame&, line: Rect, prefix: const u8[:], text: const u8[:],
               cursor: i64, style: Style, suggestion: const u8[:] = "",
               regex: bool = false, kind: CursorShape = CursorShape.Bar) {
    if area(line) == 0 { f.cursor = Cursor {}; return; }
    fill(f, line, f.background);
    let _ = set_string(f, line.x, line.y, prefix, line.width, style);
    var input = clip_left(line, text_width(prefix));
    if input.width > 2 { input = clip_right(input, 2); }
    if input.width == 0 { f.cursor = Cursor {}; return; }
    if text.len == 0 {
        if suggestion.len > 0 {
            let _ = set_string(f, input.x, input.y, suggestion, input.width,
                               patch(f.background, get_style(f.theme, "ui.text.inactive")), false, true);
        }
        set_cursor(f, input.x, input.y, kind);
        return;
    }
    let window = input_window(text, cursor, input.width);
    var spans: Highlight[>..] = [];
    var colors = OverlayCursor {};
    let plain = if regex && !prompt_highlights(f, text, window, spans) {
        patch(f.background, get_style(f.theme, "markup.raw.inline"))
    } else { style };
    var x = input.x;
    if window.elide_left { put(f, x, input.y, "…", 1, style); x += 1; }
    var p = window.start;
    while p < window.end {
        let end = hx::next_grapheme(text, p, true);
        let cell = text[p..end];
        let width = prompt_width(cell);
        let paint = if spans.len == 0 { plain } else { patch(plain, overlay_at(colors, spans, p)) };
        if text[p] == '\t' {
            for j in width { put(f, x+j, input.y, " ", 1, paint); }
        } else { put(f, x, input.y, display_grapheme(cell), width, paint); }
        x += width;
        p = end;
    }
    if window.elide_right { put(f, x, input.y, "…", 1, style); }
    set_cursor(f, input.x+window.column, input.y, kind);
}

fn prompt(f: Frame&, prefix: const u8[:], text: const u8[:], cursor: i64,
          suggestion: const u8[:] = "", regex: bool = false, kind: CursorShape = CursorShape.Bar) {
    if f.bounds.height == 0 { return; }
    prompt_line(f, rect(0, f.bounds.height-1, f.bounds.width, 1), prefix, text, cursor, f.base, suggestion, regex,
                kind);
}

// KeyEvent::key_sequence_format displays a single grapheme as itself
// and brackets longer key names, including "space" and modifier chords.
fn pending_keys(out: u8[>..]&, prefix: const u8[:], sticky: const u8[:] = "") {
    if prefix == sticky { return; }
    var start = 0;
    if sticky.len > 0 && starts_with(prefix, sticky) && prefix[sticky.len] == ' ' {
        start = sticky.len+1;
    }
    for p in start..prefix.len+1 {
        if p < prefix.len && prefix[p] != ' ' { continue; }
        let key = prefix[start..p];
        if key.len > 0 {
            if hx::next_grapheme(key, 0, true) == key.len { out.append(key); }
            else { format(out, "<", key, ">"); }
        }
        start = p+1;
    }
}

fn message(f: Frame&, text: const u8[:], error: bool = false, pending: const u8[:] = "",
           restricted: bool = false, recording: i64 = -1) {
    if f.bounds.height == 0 { return; }
    let line = rect(0, f.bounds.height-1, f.bounds.width, 1);
    // A tall keymap help panel can extend to this row.
    let style = get_style(f.theme, if error { "error" } else { "ui.text" });
    let used = set_string(f, line.x, line.y, text, line.width, style, true, true);
    if line.width-used <= 15 { return; }
    let keys = get_style(f.theme, "ui.text");
    let badge = patch(keys, Style { fg: INDEXED+3, add: BOLD, .. });
    let after = right(line)-(if recording >= 0 { 3 } else { 0 });
    let edge = after-(if restricted { 3 } else { 0 });
    if pending.len > 0 {
        // EditorView takes the last 15 UTF-8 bytes if that slice starts
        // at a scalar boundary, otherwise it retains the entire sequence.
        let first = max(0, pending.len-15);
        let text = if (pending[first] & 192) == 128 { pending } else { pending[first..] };
        let _ = set_string(f, max(0, edge-15), line.y, text, line.width, keys, true);
    }
    if restricted {
        let _ = set_string(f, edge, line.y, "[⚠]", 3, badge, true);
    }
    if recording >= 0 {
        var label: u8[>..] = [];
        label.push('[');
        push_utf8(label, recording);
        label.push(']');
        let _ = set_string(f, after, line.y, label, 3, badge, true);
    }
}

// Command completion is column-major. Selecting past the last visible
// entry replaces the whole grid, preserving the prompt and its caret.
fn prompt_suggestions(f: Frame&, items: const u8[:], selected: i64,
                      documentation: const u8[:] = "", styles: const walk::EntryKind[:] = []) {
    var ends: i64[>..] = [];
    let longest = line::index_labels(items, ends);
    prompt_suggestions(f, items, selected, documentation, styles, ends, longest);
}

fn prompt_suggestions(f: Frame&, items: const u8[:], selected: i64, documentation: const u8[:],
                      styles: const walk::EntryKind[:], ends: const i64[:], longest: i64) {
    let a = clip_bottom(f.bounds, 1);
    if a.width == 0 { return; }
    let columns = max(1, a.width / max(30, longest));
    let col_width = (a.width-columns) / columns;
    let height = min(min(10, a.height), (ends.len+columns-1) / columns);
    let top = bottom(a) - height;
    if height > 0 {
        let page = columns * height;
        let offset = max(0, selected) / page * page;
        let normal = cleared(f, "ui.menu");
        let active = patch(normal, get_style(f.theme, "ui.menu.selected"));
        let directory = patch(normal, get_style(f.theme, "ui.text.directory"));
        let symlink = patch(normal, get_style(f.theme, "ui.text.symlink"));
        fill(f, rect(a.x, top, a.width, height), normal);
        for i in offset..min(ends.len, offset+page) {
            let label = line::indexed(items, ends, i);
            let x = a.x + (i-offset) / height * (1+col_width);
            let y = top + (i-offset) % height;
            let style = if i == selected { active }
                        else if i >= styles.len { normal }
                        else if styles[i] == walk::EntryKind.Directory { directory }
                        else if styles[i] == walk::EntryKind.Symlink { symlink }
                        else { normal };
            let _ = set_string(f, x, y, label, max(0, col_width-1), style, false, true);
        }
    }
    if documentation.len == 0 || f.bounds.height < 2 { return; }
    // Text::required_size measures at three completion columns before
    // intersecting with the terminal. The box may overlap the grid on
    // short screens. Prompt::render paints the input over the final row.
    let width = min(90, a.width);
    let _, required = text_required_size(documentation, 86);
    let h = min(f.bounds.height, required+2);
    let style = cleared(f, "ui.help");
    let box = bordered(f, rect(a.x, max(0, top-h), width, h), "", style, style);
    var rows: TextLine[>..] = [];
    let text = clip_right(clip_left(box, 1), 1);
    if area(text) == 0 { return; }
    let _ = plain_layout(documentation, text.width, rows);
    plain_text(f, text, documentation, rows, style);
}
