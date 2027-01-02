// Reproducible editor rendering profiles. Timings are observations, not
// flaky thresholds. The synthetic input exercises real syntax and locals.
import os;
import core.syntax;
import core.syntax.tree_sitter;
import core.syntax.highlighter;
import core.syntax.transport;
import core.selection;
import core.graphemes;
import core.line_ending;
import term.ui.editor;
import term.ui.picker;
import term.ui.line;
import term.ui.picker_match;
import term.ui.picker_query;
import term.ui.completion;
import term.ui.completion_preview;
import term.ui.lsp.signature_help;

fn measure(label: const u8[:], frames: i64, lines: i64, edit: bool, scroll: bool,
           data: u8[:] , revision: i64&, view: tui::Viewport&, f: tui::Frame&) {
    var opts = tui::Options { language: syntax::language_id("rust"), .. };
    let start = clock_ns();
    var out: u8[>..] = [];
    var emitted = 0;
    let width = data.len/lines;
    for i in frames {
        let row = if scroll { lines-90-i } else { lines-50 };
        let cursor = row*width+4+i%4;
        if edit { revision += 1; data[cursor] = if data[cursor] == 'a' { 'b' } else { 'a' }; }
        hx::index_lines(data, revision);
        opts.revision = revision;
        let selection: hx::Range[1] = [hx::range(cursor, cursor+1)];
        tui::begin_frame(f, 120, 40, "default");
        tui::draw_view(f, tui::rect(0, 0, 120, 39), view, data, selection, 0, "sample.rs", editor::Mode.Normal, edit, true, opts);
        out.clear();
        tui::end_frame(f, out);
        emitted += out.len;
    }
    print(label, " ", (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
}

// A large prefix can exceed the response cap of one locals query. Visit
// the same function and cross several checkpoints in both directions.
fn local_windows(lines: i64) {
    let sample = "fn plus_one(x: i32) -> i32 { x + GLOBAL }\n";
    var data: u8[>..] = [];
    for _ in lines { data.append(sample); }
    let first = (lines-600)*sample.len;
    var marks: ts::Mark[>..] = [];
    let begin = clock_ns();
    if !ts::highlights("rust", data, first, first+38*sample.len, 800000, 6, marks) { return; }
    let cold = clock_ns()-begin;
    let count = marks.len;
    let start = clock_ns();
    let jumps = [130, 550, 670, 530, 0, -410];
    for offset in jumps {
        let at = first-offset*sample.len;
        marks.clear();
        assert(ts::highlights("rust", data, at, at+38*sample.len, 800000, 6, marks));
        assert(marks.len == count);
        var parameters = 0;
        for &m in marks { if m.name == "variable.parameter" { parameters += 1; } }
        assert(parameters == 76);
    }
    print("Rust locals ", lines, " lines, cold ", cold/1000000, " ms, nearby jumps ",
          (clock_ns()-start)/1000/jumps.len, " us/frame  ", count, " marks/frame");
}

// A select-all regex produces one selection per matching line. The
// primary moves near EOF while the thousands of earlier ranges stay put.
fn selection_frames(count: i64, moving: bool, columns: bool, wrapped: bool = false) {
    var text: u8[>..] = [];
    var ranges: hx::Range[>..] = [];
    for i in count {
        ranges.push(hx::range(text.len, text.len+4));
        text.append(if wrapped { "word word word " } else { "word word word\n" });
    }
    let revision = if wrapped { 837025 } else { 837024 };
    hx::index_lines(text, revision);
    let opts = tui::Options { cursorcolumn: columns, diagnostic_view: 35, soft_wrap: wrapped,
                              syntax: false, revision: revision, .. };
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    var emitted = 0;
    var start = clock_ns();
    let frames = if columns { 6 } else { 30 };
    for i in frames+1 {
        let primary = count-4-(if moving { i%5 } else { 0 });
        tui::begin_frame(f, 114, 34, "default");
        if wrapped {
            for j in 64 { tui::inlay(f, ranges[count-64+j].anchor+2, ": usize "); }
        }
        tui::draw_view(f, f.bounds, vp, text, ranges, primary, "a.txt", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::end_frame(f, out);
        if i == 0 { start = clock_ns(); }
        else { emitted += out.len; }
    }
    if !moving { assert(f.render_hits == frames && emitted == 0); }
    print(count, " selections, moving ", moving, " cursorcolumn ", columns, " wrapped ", wrapped, " ",
          (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
}

// Exercise viewport clipping with complete service replies. Include the
// cost of ingesting the reports, as the real editor does on each frame.
fn decoration_frames(kind: i64) {
    let rows = 15000;
    let sample = "word #FFAABB word\n";
    var text: u8[>..] = [];
    for i in rows { text.append(sample); }
    let opts = tui::Options { diagnostic_view: 36, color_swatches: kind == 2, color_values: true,
                              syntax: false, revision: 837026, .. };
    hx::index_lines(text, opts.revision);
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    var emitted = 0;
    var start = clock_ns();
    let frames = 8;
    for i in frames+1 {
        tui::begin_frame(f, 114, 34, "default");
        for j in rows {
            let at = j*sample.len;
            if kind == 0 { tui::diagnostic(f, j, at, at+4, j%4+1, "Yet another unresolved reference"); }
            else { tui::document_color(f, at+5, at+12, 1.0, 0.2, 0.3, 1.0); }
        }
        let primary = (rows-4-i%5)*sample.len;
        tui::draw_view(f, f.bounds, vp, text, [hx::point(primary)], 0, "a.txt", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::end_frame(f, out);
        if i == 0 { start = clock_ns(); }
        else { emitted += out.len; }
    }
    print(rows, " ", if kind == 0 { "diagnostics" } else if kind == 1 { "colors" } else { "colors and swatches" },
          " ", (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
}

fn main() {
    var lines = 10000;
    if arg_count() > 1 {
        var count: u8[>..] = [];
        arg(1, count);
        let n, ok = parse_int(count);
        if ok { lines = clamp(n, 100, 100000); }
    }
    var data: u8[>..] = [];
    for _ in lines { data.append("fn plus_one(x: i32) -> i32 { x + 1 }\n"); }
    print("Rust ", lines, " lines, native grammar ", ts::parser_for("rust") >= 0);
    var f = tui::Frame {};
    var view = tui::Viewport {};
    var revision = 1;
    measure("initial", 1, lines, false, false, data, revision, view, f);
    measure("cursor ", 12, lines, false, false, data, revision, view, f);
    measure("scroll ", 12, lines, false, true, data, revision, view, f);
    measure("edit   ", 5, lines, true, false, data, revision, view, f);
    ts::shutdown();
    if lines >= 2000 && ts::available("rust") { local_windows(lines); }
    ts::shutdown();
    if ts::parser_for("rust") >= 0 { rust_injections(lines); }
    ts::shutdown();
    if ts::available("rust") && ts::available("markdown-rustdoc") { rust_documentation(lines); }
    ts::shutdown();
    if ts::available("rust") { same_language_files(min(lines, 12000)); }
    ts::shutdown();
    giant_line(false);
    giant_line(true);
    wrapped_cursor();
    wrapped_edits("alpha+beta+2+", "ASCII", revision);
    wrapped_edits("漢字の長い行", "CJK", revision);
    annotated_frames(false);
    annotated_frames(true);
    annotated_line();
    selection_frames(120000, false, false);
    selection_frames(120000, true, false);
    selection_frames(120000, true, true);
    selection_frames(600, true, true, true);
    for kind in 3 { decoration_frames(kind); }
    preview_frames();
    var source: u8[>..] = [];
    if arg_count() > 2 { arg(2, source); }
    split_frames(source);
    picker_frames();
    for table in [pick::Table.Files, pick::Table.Diagnostics, pick::Table.WorkspaceDiagnostics] {
        picker_offsets(table);
    }
    completion_frames(25000);
    completion_previews();
    popup_frames();
    ts::shutdown();
}

// Exercise the source snapshot near EOF, including a different-length
// replacement that shifts the document suffix and UTF-8 byte mapping.
fn completion_previews() {
    let row = "pr in the source line with a little content\n";
    var text: u8[>..] = [];
    for i in 180000 { text.append(row); }
    let at = 179900*row.len;
    let opts = tui::Options { scrolloff: 2, diagnostic_view: 0, syntax: false, revision: 85101, .. };
    hx::index_lines(text, opts.revision);
    let ranges = [hx::point(at+2)];
    var edits = [svc::Edit { start: at, end: at+2, a: 0, b: 0 }];
    var out: u8[>..] = [];
    let frames = 24;
    for alternative in ["prefix", "proper", "pronoun"] {
        var f = tui::Frame {};
        var vp = tui::Viewport {};
        tui::begin_frame(f, 115, 31, "default");
        tui::draw_view(f, f.bounds, vp, text, ranges, 0, "a.txt", editor::Mode.Insert, false, true, opts);
        var start = 0;
        var emitted = 0;
        for i in frames+1 {
            let label = if i%2 == 0 { "prefix" } else { alternative };
            edits[0].b = label.len;
            tui::begin_frame(f, 115, 31, "default");
            tui::draw_completion_view(f, f.bounds, vp, text, ranges, 0, "a.txt", editor::Mode.Insert, false, true, opts, edits, label);
            assert(f.provisional_text.len == text.len+label.len-2);
            assert(f.provisional_text[at..at+label.len] == label && f.provisional_view.cache.row == 179900);
            out.clear();
            tui::end_frame(f, out);
            if i == 0 { start = clock_ns(); }
            else { emitted += out.len; }
        }
        print("Completion preview ", text.len, " bytes, prefix / ", alternative, " ",
              (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
    }
    hx::invalidate_lines();
}

// Changing the selection leaves the full provider response in place.
// Compare the cost of rebuilding the row index with ten-row repaints.
fn completion_frames(count: i64) {
    let frames = 32;
    var labels: u8[>..] = [];
    for i in count {
        if i > 0 { labels.push('\n'); }
        format(labels, "generated_method_", i, "\tmethod");
    }
    var baseline = 0;
    var out: u8[>..] = [];
    for cached in [false, true] {
        var f = tui::Frame {};
        var start = 0;
        var emitted = 0;
        for i in frames+1 {
            tui::begin_frame(f, 144, 36, "default");
            tui::set_cursor(f, 14, 6, tui::CursorShape.Bar);
            let revision = if cached { 0 } else { i };
            tui::completion(f, labels, i+10, "", [], [28, 10], revision);
            assert(f.list_count == count && f.list_offset == i+1);
            out.clear();
            tui::end_frame(f, out);
            if i == 0 { start = clock_ns(); }
            else { emitted += out.len; }
        }
        if cached { assert(emitted == baseline); }
        else { baseline = emitted; }
        print("Completion ", count, " rows, cached ", cached, " ",
              (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
    }
}

// The two simultaneously visible cards have different widths and content.
// Scrolling the signature must not evict the completion document.
fn popup_frames() {
    var doc: u8[>..] = [];
    let label = "fn foo(name: &str, value:i64)\n\n";
    doc.append(label);
    for i in 1300 {
        format(doc, i, ". **Example** [docs](link) perform a test on `name` and return *value*.\n");
    }
    let frames = 12;
    var baseline = 0;
    for cached in [false, true] {
        var f = tui::Frame {};
        var out: u8[>..] = [];
        var start = 0;
        var emitted = 0;
        for i in frames+1 {
            tui::begin_frame(f, 144, 36, "default");
            tui::set_cursor(f, 14, 17, tui::CursorShape.Bar);
            if !cached { f.popup_source.clear(); f.signature.bytes.clear(); }
            tui::completion(f, "one\tword\ntwo\tword", 0, doc[label.len..]);
            tui::signature_help(f, doc, "rust", 3, 6, 0, 1, i*10);
            assert(f.popup_attached && f.popup_scrollable);
            out.clear();
            tui::end_frame(f, out);
            if i == 0 { start = clock_ns(); }
            else { emitted += out.len; }
        }
        if cached { assert(emitted == baseline); }
        else { baseline = emitted; }
        print("Completion + signature ", doc.len, " bytes, cached ", cached, " ",
              (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
    }
}

// A language server typically keeps one viewport of context on each
// side of the visible area. Move the cursor while these hints are stable.
fn annotated_frames(wrapped: bool) {
    let line = "let values = transform(source, filter, options);\n";
    let frames = 36;
    let count = 120;
    var text: u8[>..] = [];
    for i in count { text.append(line); }
    let revision = if wrapped { 26001 } else { 26000 };
    var opts = tui::Options { soft_wrap: wrapped, revision: revision, .. };
    opts.diagnostics.other_lines = 2;
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    hx::index_lines(text, revision);
    var start = clock_ns();
    var emitted = 0;
    for i in frames+1 {
        tui::begin_frame(f, 120, 40, "default");
        for n in count {
            let at = line.len*n;
            tui::inlay(f, at+10, ": Result<Vec<f32>, Box<dyn std::error::Error>>", tui::INHERIT, tui::InlayKind.Type);
            tui::inlay(f, at+23, "input: ", tui::INHERIT, tui::InlayKind.Parameter);
            tui::inlay(f, at+31, "predicate: ", tui::INHERIT, tui::InlayKind.Parameter);
            tui::inlay(f, at+39, "config: ", tui::INHERIT, tui::InlayKind.Parameter);
            if n%4 == 0 { tui::diagnostic(f, n, at+4, at+10, 2, "Unused variable"); }
        }
        let at = 60*line.len+(i%36);
        tui::draw_view(f, tui::rect(0, 0, 120, 39), vp, text, [hx::range(at, at+1)],
                       0, "a.rs", editor::Mode.Normal, false, true, opts);
        out.clear();
        tui::end_frame(f, out);
        if i == 0 { start = clock_ns(); }
        else { emitted += out.len; }
    }
    print("Inlays ", if wrapped { "wrapped " } else { "plain   " },
          (clock_ns()-start)/1000/frames, " us/frame  ", emitted/frames, " bytes/frame");
}

// A single long physical line with hints must support bounded repeated
// seeks by source byte and by visual row, including when a hint wraps.
fn annotated_line() {
    var data: u8[>..] = [];
    for i in 5000 { data.append("alpha+beta+2+"); }
    let opts = tui::Options { soft_wrap: true, revision: 26002, .. };
    hx::index_lines(data, opts.revision);
    var f = tui::Frame {};
    var view = tui::Viewport {};
    var out: u8[>..] = [];
    for label, i in ["initial", "steady "] {
        let start = clock_ns();
        let frames = if i == 0 { 1 } else { 6 };
        var emitted = 0;
        for j in frames {
            tui::begin_frame(f, 120, 40, "default");
            for n in 64 { tui::inlay(f, n*1000+5, ": Result<Vec<f32>, Box<dyn std::error::Error>>"); }
            let at = data.len-40+j;
            tui::draw_view(f, tui::rect(0, 0, 120, 39), view, data, [hx::range(at, at+1)],
                           0, "a.txt", editor::Mode.Normal, false, true, opts);
            out.clear();
            tui::end_frame(f, out);
            emitted += out.len;
        }
        print("Inlays long line ", label, " ", (clock_ns()-start)/1000/frames,
              " us/frame  ", emitted/frames, " bytes/frame");
    }
}

// Generic macro arguments are parsed using Rust inside Rust. A visible
// token tree should not evict the full document between cursor moves.
fn rust_injections(lines: i64) {
    let ordinary = "fn sample() { let x = some(1,2,3); }\n";
    let embedded = "fn sample() { let x = vec![1,2,3]; }\n";
    assert(ordinary.len == embedded.len);
    var data: u8[>..] = [];
    for i in lines { data.append(if i%4 == 0 { embedded } else { ordinary }); }
    var marks: ts::Mark[>..] = [];
    let first = (lines-70)*ordinary.len;
    let past = first+38*ordinary.len;
    var revision = 22000;
    assert(ts::highlights("rust", data, first, past, revision, 0, marks));
    for label, i in ["scroll", "edit"] {
        let start = clock_ns();
        var retained = 0;
        var captures = 0;
        let frames = 8;
        for j in frames {
            let shift = j*ordinary.len;
            if i == 1 { data[first+shift+3] = 'z'; revision += 1; }
            marks.clear();
            assert(ts::highlights("rust", data, first+shift, past+shift, revision, 0, marks));
            let parser = ts::parser_for("rust");
            if parser >= 0 && ts::parsers[parser].revision == revision { retained += 1; }
            captures += marks.len;
        }
        print("Rust macros ", label, " ", (clock_ns()-start)/1000/frames,
              " us/frame  host retained ", retained, "/", frames, "  ", captures/frames, " marks/frame");
    }
}

// Rustdoc uses injection.combined. A small viewport can still include
// a layer whose noncontiguous source ranges span the whole document.
fn rust_documentation(lines: i64) {
    let group = "/// Example with *emphasis* and \x60code\x60.\n///\nfn sample() { let x = 1; }\n";
    var data: u8[>..] = [];
    for _ in min(lines, 12000)/3 { data.append(group); }
    var marks: ts::Mark[>..] = [];
    let first = data.len-21*group.len;
    let past = first+12*group.len;
    var revision = 23000;
    for label, i in ["initial", "scroll", "edit"] {
        let start = clock_ns();
        let frames = if i == 0 { 1 } else { 4 };
        var captures = 0;
        for j in frames {
            let shift = j*group.len;
            if i == 2 { data[first+shift+5] = 'z'; revision += 1; }
            marks.clear();
            assert(ts::highlights("rust", data, first+shift, past+shift, revision, 0, marks));
            captures += marks.len;
        }
        print("Rustdoc ", label, " ", (clock_ns()-start)/1000/frames,
              " us/frame  ", captures/frames, " marks/frame");
    }
}

// Scan two different Rust documents back to back as in a vertical
// split. An edit changes only one revision on each frame.
fn same_language_files(lines: i64) {
    let a = "fn first(x: i32) -> i32 { x + 1 }\n";
    let b = "fn other(y: u64) -> u64 { y * 2 }\n";
    assert(a.len == b.len);
    var left: u8[>..] = [];
    var right: u8[>..] = [];
    for _ in lines { left.append(a); right.append(b); }
    var revisions = [24000, 24001];
    var marks: ts::Mark[>..] = [];
    for label, i in ["initial", "scroll", "edit"] {
        let frames = if i == 0 { 1 } else { 4 };
        let start = clock_ns();
        var captures = 0;
        for j in frames {
            let first = (lines-65+j)*a.len;
            let past = first+38*a.len;
            if i == 2 {
                if j%2 == 0 { left[first+3] = 'z'; } else { right[first+3] = 'z'; }
                revisions[j%2] = 24002+j;
            }
            for doc in 2 {
                ts::bind_document(doc, revisions[doc]);
                marks.clear();
                let text = if doc == 0 { left[..] } else { right[..] };
                assert(ts::highlights("rust", text, first, past, revisions[doc], 0, marks));
                captures += marks.len;
            }
        }
        print("Rust pair ", label, " ", (clock_ns()-start)/1000/frames,
              " us/frame  ", captures/frames, " marks/frame");
    }
}

fn wrapped_cursor() {
    var data: u8[>..] = [];
    let line = "fn sample() { let value = \"some words to cross the wrap column\"; }\n";
    for _ in 500 { data.append(line); }
    let opts = tui::Options { soft_wrap: true, revision: 1025, .. };
    hx::index_lines(data, opts.revision);
    for full in [true, false] {
        var view = tui::Viewport { width: 30, height: 40, .. };
        var rows: tui::VisualLine[>..] = [];
        let start = clock_ns();
        for i in 200 {
            let row = 100+i;
            let at = row*line.len+24;
            if full {
                rows.clear();
                let _ = tui::visible_rows(rows, data, view, opts, at, row, 501, []);
            } else { tui::follow_wrapped(data, view, opts, at, row); }
        }
        print(if full { "wrapped layout " } else { "wrapped follow " },
              (clock_ns()-start)/200/1000, " us/key  top ", view.top, "+", view.wrap_offset);
    }
}

fn giant_line(wrapped: bool) {
    var data: u8[>..] = [];
    for _ in 30000 { data.append("alpha+beta+2+"); }
    var view = tui::Viewport {};
    var f = tui::Frame {};
    var out: u8[>..] = [];
    let opts = tui::Options { soft_wrap: wrapped, language: tui::GOOSE_LANGUAGE, revision: 1024, .. };
    hx::index_lines(data, opts.revision);
    for label, i in ["first ", "repeat", "left  ", "right "] {
        let start = clock_ns();
        let frames = if i == 0 { 1 } else { 4 };
        for j in frames {
            let at = data.len-40 + (if i == 2 { -j } else if i == 3 { j } else { 0 });
            let selection: hx::Range[1] = [hx::range(at, at+1)];
            tui::begin_frame(f, 120, 40, "default");
            tui::draw_view(f, tui::rect(0, 0, 120, 39), view, data, selection, 0, "sample.goose", editor::Mode.Normal, false, true, opts);
            out.clear();
            tui::end_frame(f, out);
        }
        print(if wrapped { "wrapped line " } else { "one long line " }, label, " ", (clock_ns()-start)/1000/frames, " us/frame");
    }
}

fn wrapped_edits(fragment: const u8[:], label: const u8[:], revision: i64&) {
    var data: u8[>..] = [];
    while data.len < 1048576 { data.append(fragment); }
    var rows: tui::VisualLine[>..] = [];
    revision++;
    var opts = tui::Options { soft_wrap: true, revision: revision, .. };
    let start = clock_ns();
    tui::format_line(rows, data, 0, 0, data.len, 120, opts, [], data.len, -1, 40);
    let warm = clock_ns();
    for _ in 24 {
        rows.clear();
        tui::advance_wraps(data.len, revision, revision+1);
        data.push('b');
        revision++;
        opts.revision = revision;
        tui::format_line(rows, data, 0, 0, data.len, 120, opts, [], data.len, -1, 40);
        assert(rows.len > 0 && rows[rows.len-1].end == data.len+1);
    }
    print("wrapped ", label, " 1 MiB ", (warm-start)/1000, " us initially, ", (clock_ns()-warm)/24000, " us/edit");
}

fn preview_frames() {
    var data: u8[>..] = [];
    let line = "fn plus_one(x: i32) -> i32 { x + 1 }\n";
    for _ in 250000 { data.append(line); }
    var f = tui::Frame {};
    var opts = tui::Options {};
    for label, i in ["top", "near EOF", "inactive", "active", "minified", "wrapped"] {
        if i == 2 || i == 3 {
            opts.revision = 27000;
            if i == 3 { hx::index_lines(data, opts.revision); }
            // Warm the inactive document's line checkpoint.
            tui::begin_frame(f, 120, 40, "default");
            tui::render_preview(f, tui::rect(60, 0, 60, 38), "large.rs", data, 249991, opts);
        }
        if i == 4 {
            opts.revision = -1;
            for &c in data { if c == '\n' { c = ' '; } }
        }
        if i == 5 { opts.soft_wrap = true; }
        let start = clock_ns();
        let frames = 3;
        for j in frames {
            tui::begin_frame(f, 120, 40, "default");
            let row = if i >= 1 && i <= 3 { 249990-j } else { 0 };
            tui::render_preview(f, tui::rect(60, 0, 60, 38), "large.rs", data, row, opts);
            if row > 0 { assert(tui::source_byte(f, 62, 19) == row*line.len); }
        }
        print("preview ", data.len, " bytes ", label, " ", (clock_ns()-start)/1000/frames, " us/frame");
    }
}

// Repaint unchanged views while a popup, selection or cursor moves in
// front of them. Time through the terminal diff after one warm-up frame.
const REPLAY_FRAMES = 120;

fn split_frames(path: const u8[:]) {
    var text: u8[>..] = [];
    let line = "    sample(\"checking columns 界\", values[index + 1], true);\n";
    var first = line.len*30+6;
    if path.len > 0 {
        if !read_file(path, text) { print("Cannot read split benchmark source ", path); return; }
        first = hx::line_pos(text, hx::line_count(text)/2);
        print("Split source ", path, " (", text.len, " bytes)");
    } else {
        for _ in 120 { text.append(line); }
    }
    let file = if path.len > 0 { path } else { "sample.goose" };
    var points = [0;12];
    points[0] = first;
    for i in 1..12 { points[i] = hx::next_grapheme(text, points[i-1], true); }
    hx::index_lines(text, 2020);
    for count in [1, 2, 4] {
        for moving in [false, true] {
            let uncached, total = replay_frames(text, file, points, count, moving, false);
            let cached, after = replay_frames(text, file, points, count, moving, true);
            assert(total == after);
            print("split ", count, if moving { " moving " } else { " static " },
                  uncached, " -> ", cached, " us/frame  ", total/REPLAY_FRAMES, " bytes/frame");
        }
    }
}

fn replay_frames(text: const u8[:], file: const u8[:], points: const i64[:],
                 count: i64, moving: bool, cached: bool) -> i64, i64 {
    let frames = REPLAY_FRAMES;
    var out: u8[>..] = [];
    var views = [tui::Viewport {};4];
    var f = tui::Frame {};
    // Warm up syntax, viewport layout, terminfo and theme resolution
    // identically. Only body replay differs between the two runs.
    var start = 0;
    var emitted = 0;
    for step in frames+1 {
        if step == 1 { start = clock_ns(); }
        tui::begin_frame(f, 160, 50, "default");
        for i in count {
            let opts = tui::Options { diagnostic_view: if cached { i } else { -1 },
                                      soft_wrap: true, indent_guides: true, revision: 2020, .. };
            let at = points[if moving && i == count-1 { step%points.len } else { 0 }];
            let selection = [hx::point(at)];
            let pane = tui::rect(i*(160/count), 0, 160/count-1, 49);
            tui::draw_view(f, pane, views[i], text, selection, 0, file, editor::Mode.Normal, false, i == count-1, opts);
        }
        out.clear();
        tui::end_frame(f, out);
        if step != 0 { emitted += out.len; }
    }
    return (clock_ns()-start)/1000/frames, emitted;
}

fn table_name(table: pick::Table) -> const u8[:] {
    match table { Files => "Files", Buffers => "Buffers", Diagnostics => "Diagnostics", _ => "Workspace diagnostics" }
}

// A query can leave enough matches that scanning from the start to the
// selected row costs more than drawing the rest of the picker combined.
fn picker_offsets(table: pick::Table) {
    let count = 100000;
    let frames = 40;
    var labels: u8[>..] = [];
    for row in count {
        if row > 0 { labels.push('\n'); }
        if table != pick::Table.Files { labels.append("WARN\trust-analyzer\tE123\t"); }
        if table != pick::Table.Diagnostics {
            format(labels, "vendor/source/examples/helix-term/src/commands/interactive/sample_document_", row, ".rs");
            if table != pick::Table.Files { labels.append(":100\t"); }
        }
        if table != pick::Table.Files { format(labels, "Unknown type declaration #", row, "\rcontinued text"); }
    }
    let query = if table == pick::Table.Files { "samp" } else if table == pick::Table.Diagnostics { "type" }
                else { "type %path samp %severity W" };
    var candidates: i64[>..] = [];
    var items: u8[>..] = [];
    let start = clock_ns();
    if table == pick::Table.Files { pick::filter(labels, query, candidates, items, true, true); }
    else { pick::filter_columns(table, labels, query, candidates, items); }
    let filter_us = (clock_ns()-start)/1000;
    assert(candidates.len == count);
    if table != pick::Table.Files {
        var stepped: i64[>..] = [];
        var labels_out: u8[>..] = [];
        var pending = true;
        var steps = 0;
        var worst = 0;
        while pending {
            let now = clock_ns();
            pending = pick::filter_columns_step(table, labels, query, stepped, labels_out, steps == 0, now+4000000);
            worst = max(worst, (clock_ns()-now)/1000);
            steps += 1;
        }
        assert(stepped == candidates && labels_out == items && !pick::filter_pending());
        print("picker ", table_name(table), " sliced filter ", steps, " turns, slowest ", worst, " us");
        pick::cancel_filter();
    }
    var before = 0;
    var total = 0;
    var selected = 0;
    for reuse in [false, true] {
        var f = tui::Frame {};
        var out: u8[>..] = [];
        var previous = -1;
        var offset = -1;
        var active = 0;
        var emitted = 0;
        let begin = clock_ns();
        for i in frames {
            let row = count/2+i;
            if reuse {
                offset = line::row_start(items, row, count, previous, offset);
                previous = row;
            }
            active += line::nth(items, row, previous, offset).len;
            tui::begin_frame(f, 144, 36, "default");
            tui::picker(f, table, query, items, row, count, -1, "", "", -1, tui::Options {}, count,
                        false, "", -1, false, "", offset);
            out.clear();
            tui::end_frame(f, out);
            emitted += out.len;
        }
        let us = (clock_ns()-begin)/1000/frames;
        if reuse {
            assert(total == emitted && selected == active);
            print("picker ", table_name(table), " ", count, " rows filter ", filter_us, " us  ", before, " -> ", us,
                  " us/frame  ", emitted/frames, " bytes/frame");
        } else { before = us; total = emitted; selected = active; }
    }
}

fn picker_frames() {
    let count = 4096;
    let frames = REPLAY_FRAMES;
    var items: u8[>..] = [];
    var out: u8[>..] = [];
    for table in [pick::Table.Files, pick::Table.Buffers, pick::Table.Diagnostics] {
        items.clear();
        for row in count {
            if table == pick::Table.Buffers { format(items, row, "\t+\t"); }
            if table == pick::Table.Diagnostics {
                format(items, "WARN\trust-analyzer\tE9876\tunknown field in sample_document_", row, " (type 表)\n");
            } else {
                format(items, "vendor/source/examples/helix-term/src/commands/interactive/表/sample_document_", row, ".rs\n");
            }
        }
        var before = 0;
        var total = 0;
        for reuse in [false, true] {
            var f = tui::Frame {};
            let start = clock_ns();
            var emitted = 0;
            for step in frames {
                if !reuse { f.picker_rows.entries.clear(); }
                tui::begin_frame(f, 160, 50, "default");
                tui::picker(f, table, "smdoc", items, step, count, -1, "", "", -1, tui::Options {}, count);
                out.clear();
                tui::end_frame(f, out);
                emitted += out.len;
            }
            let us = (clock_ns()-start)/1000/frames;
            if reuse {
                assert(total == emitted);
                print("picker ", table_name(table), " ", before, " -> ", us, " us/frame  ", emitted/frames, " bytes/frame");
            } else { before = us; total = emitted; }
        }
    }
}
