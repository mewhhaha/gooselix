// Reproducible editor rendering profiles. Timings are observations, not
// flaky thresholds. The synthetic input exercises real syntax and locals.
import os;
import core.syntax.tree_sitter;
import core.syntax.transport;
import core.selection;
import core.line_ending;
import term.ui.editor;
import term.ui.picker;

fn measure(label: const u8[:], frames: i64, lines: i64, edit: bool, scroll: bool,
           data: u8[:] , revision: i64&, view: tui::Viewport&, f: tui::Frame&) {
    var opts = tui::Options { language: "rust", .. };
    let start = clock_ns();
    var out: u8[>..] = [];
    var emitted = 0;
    let width = data.len/lines;
    for i in frames {
        let row = if scroll { lines-90-i } else { lines-50 };
        let cursor = row*width+4+i%4;
        if edit { revision += 1; data[cursor] = if data[cursor] == 'a' { 'b' } else { 'a' }; }
        hx::index_lines(data,revision);
        opts.revision = revision;
        let selection: hx::Range[1] = [hx::range(cursor,cursor+1)];
        tui::begin_frame(f,120,40,"default");
        tui::draw_view(f,tui::rect(0,0,120,39),view,data,selection,0,"sample.rs","normal",edit,true,opts);
        out.clear();
        tui::end_frame(f,out);
        emitted += out.len;
    }
    print(label," ",(clock_ns()-start)/1000/frames," us/frame  ",emitted/frames," bytes/frame");
}

fn main() {
    var lines = 10000;
    if arg_count() > 1 {
        var count: u8[>..] = [];
        arg(1,count);
        let n,ok = parse_int(count);
        if ok { lines = clamp(n,100,100000); }
    }
    var data: u8[>..] = [];
    for _ in lines { data.append("fn plus_one(x: i32) -> i32 { x + 1 }\n"); }
    print("Rust ",lines," lines, native grammar ",ts::parser_for("rust") >= 0);
    var f = tui::Frame {};
    var view = tui::Viewport {};
    var revision = 1;
    measure("initial",1,lines,false,false,data,revision,view,f);
    measure("cursor ",12,lines,false,false,data,revision,view,f);
    measure("scroll ",12,lines,false,true,data,revision,view,f);
    measure("edit   ",5,lines,true,false,data,revision,view,f);
    ts::shutdown();
    giant_line(false);
    giant_line(true);
    wrapped_cursor();
    preview_frames();
}

fn wrapped_cursor() {
    var data: u8[>..] = [];
    let line = "fn sample() { let value = \"some words to cross the wrap column\"; }\n";
    for _ in 500 { data.append(line); }
    let opts = tui::Options { soft_wrap: true, revision: 1025, .. };
    hx::index_lines(data,opts.revision);
    for full in [true,false] {
        var view = tui::Viewport { width: 30, height: 40, .. };
        var rows: tui::VisualLine[>..] = [];
        let start = clock_ns();
        for i in 200 {
            let row = 100+i;
            let at = row*line.len+24;
            if full {
                rows.clear();
                let _ = tui::visible_rows(rows,data,view,opts,at,row,501,[]);
            } else { tui::follow_wrapped(data,view,opts,at,row); }
        }
        print(if full { "wrapped layout " } else { "wrapped follow " },
              (clock_ns()-start)/200/1000," us/key  top ",view.top,"+",view.wrap_offset);
    }
}

fn giant_line(wrapped: bool) {
    var data: u8[>..] = [];
    for _ in 30000 { data.append("alpha+beta+2+"); }
    var view = tui::Viewport {};
    var f = tui::Frame {};
    var out: u8[>..] = [];
    let opts = tui::Options { soft_wrap: wrapped, language: "goose", revision: 1024, .. };
    hx::index_lines(data,opts.revision);
    for label,i in ["first ","repeat","left  ","right "] {
        let start = clock_ns();
        let frames = if i == 0 { 1 } else { 4 };
        for j in frames {
            let at = data.len-40 + (if i == 2 { -j } else if i == 3 { j } else { 0 });
            let selection: hx::Range[1] = [hx::range(at,at+1)];
            tui::begin_frame(f,120,40,"default");
            tui::draw_view(f,tui::rect(0,0,120,39),view,data,selection,0,"sample.goose","normal",false,true,opts);
            out.clear();
            tui::end_frame(f,out);
        }
        print(if wrapped { "wrapped line " } else { "one long line " },label," ",(clock_ns()-start)/1000/frames," us/frame");
    }
}

fn preview_frames() {
    var data: u8[>..] = [];
    let line = "fn plus_one(x: i32) -> i32 { x + 1 }\n";
    for _ in 250000 { data.append(line); }
    var f = tui::Frame {};
    var opts = tui::Options {};
    for label,i in ["top","near EOF","minified","wrapped"] {
        if i == 2 { for &c in data { if c == '\n' { c = ' '; } } }
        if i == 3 { opts.soft_wrap = true; }
        let start = clock_ns();
        let frames = 3;
        for j in frames {
            tui::begin_frame(f,120,40,"default");
            let row = if i == 1 { 249990-j } else { 0 };
            tui::render_preview(f,tui::rect(60,0,60,38),"large.rs",data,row,opts);
        }
        print("preview ",data.len," bytes ",label," ",(clock_ns()-start)/1000/frames," us/frame");
    }
}
