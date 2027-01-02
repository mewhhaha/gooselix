// Output each document grapheme's source byte, visual row and column.
// Inlay-only rows count toward the visual position even when no document
// grapheme is visible. The final selectable EOF cell is always included.
import std;
import os;
import core.graphemes;
import core.selection;
import term.ui.formatter;
import term.ui.text_decorations;
import tui.buffer;
import view.wrap_indicator;

// Ten fields describe a sequence of vertical motions over wrapped and
// annotated lines. Print the range and the remembered position after each.
fn motions(fields: const u8[:][:], out: u8[>..]&) {
    let width = number(fields[0]);
    let soft = fields[6] == "1";
    var opts = tui::Options { soft_wrap: soft, wrap_at_text_width: fields[4] == "1",
                              text_width: width, wrap_indicator: "", .. };
    opts.tab_width = number(fields[1]);
    opts.max_wrap = number(fields[2]);
    opts.max_indent_retain = number(fields[3]);
    var data: u8[>..] = [];
    var ignored: u8[>..] = [];
    assert(tui::view_option(opts, data, tui::Setting.SoftWrapWrapIndicator, tui::Access.Set, fields[5], ignored));
    tui::global_marker(opts, data);
    var frame = tui::Frame {};
    for hint in split(fields[7], '\x1e') {
        if hint.len == 0 { continue; }
        let pos, body, _ = split_once(hint, '=');
        tui::inlay(frame, number(pos), body);
    }
    tui::prepare_annotations(frame, soft);
    let vp = tui::Viewport { width: if opts.wrap_at_text_width { width+4 } else { width }, height: 20, .. };
    let text = fields[9];
    let first, rest, _ = split_once(fields[8], ';');
    let anchor, head, _ = split_once(first, ',');
    var r = hx::range(number(anchor), number(head));
    for step in split(rest, ';') {
        let extend = step[1] == 'x';
        let n = number(step[2..]);
        r = if step[0] == 'v' { tui::move_visual(text, r, n, extend, vp, opts, frame.inlays) }
            else { tui::move_logical(text, r, n, extend, vp, opts, frame.inlays) };
        r = hx::grapheme_aligned(text, hx::min_width_1(text, r));
        format(out, r.anchor, ",", r.head, ",", r.old_row, ",", r.old_col, ";");
    }
}

fn number(raw: const u8[:]) -> i64 {
    let n, ok = parse_int(raw);
    assert(ok);
    return n;
}

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    var frame = tui::Frame {};
    var rows: tui::VisualLine[>..] = [];
    var fields: const u8[:][>..] = [];
    for row in split(input, '\0') {
        if row.len == 0 { continue; }
        fields.clear();
        for field in split(row, '\x1f') { fields.push(field); }
        if fields.len == 10 {
            motions(fields, out);
            out.push('\n');
            continue;
        }
        assert(fields.len == 9);
        var width, _ = parse_int(fields[0]);
        var opts = tui::Options { soft_wrap: true, wrap_at_text_width: fields[4] == "1",
                                  text_width: width, wrap_indicator: "", .. };
        opts.tab_width, _ = parse_int(fields[1]);
        opts.max_wrap, _ = parse_int(fields[2]);
        opts.max_indent_retain, _ = parse_int(fields[3]);
        var data: u8[>..] = [];
        var ignored: u8[>..] = [];
        assert(tui::view_option(opts, data, tui::Setting.SoftWrapWrapIndicator, tui::Access.Set, fields[5], ignored));
        tui::global_marker(opts, data);
        let pos, _ = parse_int(fields[6]);
        let text = fields[8];
        tui::clear_decorations(frame);
        if fields[7].len > 0 { tui::inlay(frame, pos, fields[7]); }
        tui::prepare_annotations(frame, true);
        rows.clear();
        let viewport = if opts.wrap_at_text_width { width+4 } else { width };
        tui::format_line(rows, text, 0, 0, text.len, viewport, opts, frame.inlays);
        var byte = 0;
        for visual, n in rows {
            assert(byte == visual.start);
            var col = visual.prefix;
            var hint = tui::row_hints(frame.inlays, visual);
            while byte < visual.end {
                col += tui::inlay_width(frame.inlays, hint, byte, col, opts.tab_width);
                format(out, byte, ":", n, ":", col, ",");
                if byte == text.len { byte += 1; break; }
                let after = hx::next_grapheme(text, byte, true);
                col += hx::grapheme_width(text, byte, col, opts.tab_width, after);
                byte = after;
            }
        }
        assert(byte == text.len+1);
        out.push('\n');
    }
    write_stdout(out);
}
