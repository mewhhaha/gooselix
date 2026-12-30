// Output each document grapheme's source byte, visual row and column.
// Inlay-only rows count toward the visual position even when no document
// grapheme is visible. The final selectable EOF cell is always included.
import std;
import os;
import core.graphemes;
import term.ui.formatter;
import term.ui.text_decorations;
import tui.buffer;
import view.wrap_indicator;

fn main() {
    var input: u8[>..] = [];
    read_stdin(input);
    var out: u8[>..] = [];
    var frame = tui::Frame {};
    var rows: tui::VisualLine[>..] = [];
    var fields: const u8[:][>..] = [];
    for row in split(input,'\0') {
        if row.len == 0 { continue; }
        fields.clear();
        for field in split(row,'\x1f') { fields.push(field); }
        assert(fields.len == 9);
        var width,_ = parse_int(fields[0]);
        var opts = tui::Options { soft_wrap: true, wrap_at_text_width: fields[4] == "1",
                                  text_width: width, wrap_indicator: "", .. };
        opts.tab_width,_ = parse_int(fields[1]);
        opts.max_wrap,_ = parse_int(fields[2]);
        opts.max_indent_retain,_ = parse_int(fields[3]);
        var data: u8[>..] = [];
        var ignored: u8[>..] = [];
        assert(tui::layout_option(opts,data,"soft-wrap.wrap-indicator","set",fields[5],ignored));
        tui::global_marker(opts,data);
        let pos,_ = parse_int(fields[6]);
        let text = fields[8];
        tui::clear_decorations(frame);
        if fields[7].len > 0 { tui::inlay(frame,pos,fields[7]); }
        tui::prepare_annotations(frame,true);
        rows.clear();
        let viewport = if opts.wrap_at_text_width { width+4 } else { width };
        tui::format_line(rows,text,0,0,text.len,viewport,opts,frame.inlays);
        var byte = 0;
        for visual,n in rows {
            assert(byte == visual.start);
            var col = visual.prefix;
            var hint = tui::row_hints(frame.inlays,visual);
            while byte < visual.end {
                col += tui::inlay_width(frame.inlays,hint,byte,col,opts.tab_width);
                format(out,byte,":",n,":",col,",");
                if byte == text.len { byte += 1; break; }
                let after = hx::next_grapheme(text,byte,true);
                col += hx::grapheme_width(text,byte,col,opts.tab_width,after);
                byte = after;
            }
        }
        assert(byte == text.len+1);
        out.push('\n');
    }
    write_stdout(out);
}
