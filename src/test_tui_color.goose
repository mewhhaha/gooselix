import os;
import std;
import term.ui.color;
import term.ui.editor;
import term.ui.markdown;
import core.selection;

fn samples() {
    var data: u8[>..] = [];
    read_stdin(data);
    var out: u8[>..] = [];
    var colors: tui::CssColor[>..] = [];
    for record in split(data, '\0') {
        if record.len == 0 { continue; }
        let mode, rest, _ = split_once(record, ' ');
        let raw, text, _ = split_once(rest, ' ');
        let bg, valid = parse_int(raw);
        assert(valid);
        if mode == "p" { format(out, tui::parse_css_color(text, bg)); }
        else if mode == "s" {
            var fields: i64[3] = [0;3];
            for v, i in split(text, ' ') {
                let n, ok = parse_int(v);
                assert(ok);
                fields[i] = n;
            }
            let base = tui::Style {
                fg: fields[0] as i32, bg: bg as i32, underline_color: tui::INDEXED+128, underline: 4,
                add: fields[1] as i16, sub: fields[2] as i16,
            };
            let s = tui::color_swatch(base, 0x8217ca);
            assert(s.underline == base.underline && s.underline_color == base.underline_color);
            format(out, s.fg, ",", s.bg, ",", s.add, ",", s.sub);
        } else if mode == "r" {
            colors.clear();
            tui::css_color_ranges(text, bg, colors);
            for c in colors { format(out, c.start, ",", c.end, ":", c.rgb, ","); }
        } else {
            var values: f64[4] = [0.0;4];
            for v, i in split(text, ' ') {
                let n, ok = parse_flt(v);
                assert(ok);
                values[i] = n;
            }
            format(out, tui::composite_rgba(values[0], values[1], values[2], values[3], bg));
        }
        out.push('\n');
    }
    write_stdout(out);
}

// One bit per RGB background, set for a black foreground.
fn contrast() {
    var out: u8[>..] = [];
    for i in 0x200000 {
        var bits = 0;
        for shift in 8 {
            let rgb = i*8+shift;
            let s = tui::color_preview(rgb);
            assert(s.bg == rgb && (s.fg == 0 || s.fg == 0xffffff));
            assert(s.add == 0 && s.sub == (tui::DIM | tui::REVERSED));
            assert(s.underline == -1 && s.underline_color == tui::INHERIT);
            if s.fg == 0 { bits |= 1<<shift; }
        }
        out.push(bits as u8);
    }
    write_stdout(out);
}

fn main() {
    if arg_count() > 1 {
        var mode: u8[>..] = [];
        arg(1, mode);
        if mode == "contrast" { contrast(); }
        else { samples(); }
        return;
    }
    let reversed = tui::Style { bg: 0xabcdef, add: tui::REVERSED | tui::ITALIC, .. };
    let swatch = tui::color_swatch(reversed, 0x203040);
    assert(swatch.fg == 0x203040 && swatch.bg == tui::INHERIT);
    assert(swatch.add == tui::ITALIC && swatch.sub == (tui::DIM | tui::REVERSED));
    assert(tui::parse_css_color("#abc") == 0xaabbcc);
    assert(tui::parse_css_color("rgb(from red g r b / calc(alpha / 2))", 255) == 0x008080);
    assert(tui::parse_css_color("rgb(from #3030ff calc((r+g)*2) g b)") == 0xc030ff);
    assert(tui::parse_css_color("lch(from hsl(from red calc(h+90) s l / .4) l c h)") == 0x80ff00);
    assert(tui::parse_css_color("lch(from rgb(from #8bfd31 calc(r*.5) b g) l c h)") == 0x4531fd);
    assert(tui::parse_css_color("oklch(from rgb(from #882a9c calc(r*.5) b g) l c h / .5)", 0xffffff) == 0xa2ce94);
    assert(tui::parse_css_color("rgb(from hsv(240 1 1) r g b)") == 0x0000ff);
    assert(tui::parse_css_color(" red　") == 0xff0000);
    assert(tui::parse_css_color("rgb(none none NONE / none)", 0xff) == 0xff);
    assert(tui::parse_css_color("rgb(1 2,3)") == 0x010203);
    assert(tui::parse_css_color("rgb(1 2 3 4)") == 0x010203);
    assert(tui::parse_css_color("rgb(90% 91% 230)") == 0xe6e8e6);
    assert(tui::parse_css_color("hsl(810grad\t0.84\t109% / 0.5)", 0xff) == 0x7f80ff);
    assert(tui::parse_css_color("lab(50% 20 30)") == 0xa46945);
    assert(tui::parse_css_color("lch(50% 40 30)") == 0xb55d57);
    assert(tui::parse_css_color("oklab(-0.008 59% 16%)") == 0x0f0000);
    assert(tui::parse_css_color("oklch(39% -54% -371.5deg / 50%)", 0xff) == 0x2222a2);
    assert(tui::parse_css_color("oklch(100% 0 0 / 0.5)", 0) == 0x7f7f7f);
    assert(tui::parse_css_color("oklch(100% -12.3% 734.58deg / 0.5)", 255) == 0x7f7fff);
    assert(tui::parse_css_color("rgb(100% 0% 0%)") == 0xff0000);
    assert(tui::parse_css_color("hsl(.5turn 100% 50%)") == 0x00ffff);
    assert(tui::parse_css_color("ReBeccaPurple") == 0x663399);
    assert(tui::parse_css_color("rgb(255 0 0 / 50%)", 0x0000ff) == 0x800080);
    assert(tui::parse_css_color("rgb(\r255\t0\x0c0\n/\t50%)", 0x0000ff) == 0x800080);
    for color in ["oklch(63.7% 0.237 25.331)", "oklab(0.5 0.1 0.1)", "lab(50% 20 30)",
                  "lch(50% 40 30)", "hwb(0 0% 0%)"] {
        assert(tui::parse_css_color(color) >= 0);
    }
    for bad in ["bad", "beef", "ff0000", "currentColor", "var(--red)", "#abcde", "rgb(1 2)",
                "rgb(from red r g calc(b/0))", "rgb(from red r/g b)", "red blue", "hsv(0 1 1)", "rgb(1\n2)", "#ab\nc"] {
        assert(tui::parse_css_color(bad) == tui::INHERIT);
    }
    test_ranges();
    test_display();
    test_swatch_background();
    test_provider_order();
    test_visible_values();
    print("CSS color tests passed");
}

// A value crossing the viewport boundary can mask a later overlapping
// report. Keep source order without painting offscreen overlays.
fn test_visible_values() {
    var f = tui::Frame {};
    let opts = tui::Options { color_swatches: false, color_values: true, .. };
    tui::begin_frame(f, 50, 5, "default");
    for i in 10000 {
        tui::document_color(f, i*2, i*2+1, 1.0, 0.0, 0.0, 1.0);
    }
    tui::decorate_colors(f, 20002, opts);
    tui::visible_overlays(f, true, 20002, 19990, 19994);
    assert(f.highlights.len == 2 && f.inlays.len == 0);
    assert(f.highlights[0].start == 19990 && f.highlights[1].end == 19993);
    tui::begin_frame(f, 50, 5, "default");
    tui::document_color(f, 7, 10, 0.0, 0.0, 1.0, 1.0);
    tui::document_color(f, 0, 6, 1.0, 0.0, 0.0, 1.0);
    tui::document_color(f, 4, 8, 0.0, 1.0, 0.0, 1.0);
    tui::decorate_colors(f, 10, opts);
    tui::visible_overlays(f, true, 10, 5, 9);
    assert(f.highlights.len == 2);
    assert(f.highlights[0].start == 5 && f.highlights[0].end == 6 && f.highlights[0].style.bg == 0xff0000);
    assert(f.highlights[1].start == 7 && f.highlights[1].end == 9 && f.highlights[1].style.bg == 0x0000ff);
}

fn test_provider_order() {
    var f = tui::Frame {};
    var vp = tui::Viewport {};
    tui::begin_frame(f, 50, 6, "default");
    let opts = tui::Options { line_numbers: false, color_swatches: true, color_values: true, .. };
    tui::document_color(f, 2, 7, 1.0, 0.0, 0.0, 1.0);
    tui::document_color(f, 2, 5, 0.0, 1.0, 0.0, 1.0);
    tui::document_color(f, 4, 8, 1.0, 1.0, 0.0, 1.0);
    tui::document_color(f, 7, 8, 0.0, 0.0, 1.0, 1.0);
    tui::draw_view(f, f.bounds, vp, "abcdefgh\n", [hx::point(0)], 0, "", editor::Mode.Normal, false, true, opts);
    var row: u8[>..] = [];
    tui::snapshot(f, tui::rect(0, 0, 16, 1), row);
    assert(row == "ab■■  cd■ efg■ h");
    assert(tui::cell_at(f, 2, 0).style.fg == 0xff0000);
    assert(tui::cell_at(f, 3, 0).style.fg == 0x00ff00);
    for x in 2..13 { assert(tui::cell_at(f, x, 0).style.bg == 0xff0000); }
    assert(tui::cell_at(f, 15, 0).style.bg == 0x0000ff);
}

// Port of color_swatches_and_padding_follow_selection_and_cursorline_backgrounds.
fn test_swatch_background() {
    var f = tui::Frame {};
    var view = tui::Viewport {};
    let text = "color: #f00;\n";
    for mode in 4 {
        tui::begin_frame(f, 40, 5, "default");
        tui::set_style(f.theme, "ui.cursorline.primary", tui::Style { bg: 0x282828, .. });
        let selection = if mode == 2 {
            tui::Style { fg: 0x563412, bg: 0x010203, add: tui::REVERSED | tui::DIM, .. }
        } else { tui::Style { fg: 0xffffff, bg: 0x223344, .. } };
        tui::set_style(f.theme, "ui.selection.primary", selection);
        let selected = mode == 1 || mode == 2;
        let ranges = [if selected { hx::range(7, 11) } else { hx::point(0) }];
        let opts = tui::Options { line_numbers: false, cursorline: true, color_values: mode == 3, .. };
        tui::document_color(f, 7, 11, 1.0, 0.0, 0.0, 1.0);
        tui::draw_view(f, f.bounds, view, text, ranges, 0, "", editor::Mode.Normal, false, true, opts);
        let value = tui::cell_at(f, 9, 0);
        let background = if (value.style.add & tui::REVERSED) != 0 { value.style.fg } else { value.style.bg };
        assert(value.glyph == '#');
        assert(background == [0x282828, 0x223344, 0x563412, 0xff0000][mode]);
        for x in [7, 8] {
            let swatch = tui::cell_at(f, x, 0);
            assert(swatch.style.bg == background && swatch.source == 6);
            assert((swatch.style.add & (tui::DIM | tui::REVERSED)) == 0);
        }
        assert(tui::cell_at(f, 7, 0).style.fg == 0xff0000);
    }
}

fn check_css(source: const u8[:], expected: const u8[:]) {
    var colors: tui::CssColor[>..] = [];
    tui::css_color_ranges(source, tui::INHERIT, colors);
    var values: u8[>..] = [];
    for c, i in colors {
        if i > 0 { values.push('|'); }
        values.append(source[c.start..c.end]);
    }
    if expected != values { print("Expected ", expected, ", got ", values); }
    assert(expected == values);
}

fn test_ranges() {
    check_css(".bg-red-500 { background-color: var(--color-red-500) /* oklch(63.7% 0.237 25.331) = #fb2c36 */; }\n.text-blue-600\\/50 { color: color-mix(in oklab, var(--color-blue-600) /* oklch(54.6% 0.245 262.881) = #155dfc */ 50%, transparent); }",
        "oklch(63.7% 0.237 25.331)|#fb2c36|oklch(54.6% 0.245 262.881)|#155dfc|transparent");
    check_css(".x { color: var(--red /* #f00 */); background: linear-gradient(red, rgb(0 0 255)); }",
        "#f00|red|rgb(0 0 255)");
    check_css("#abc, red:blue { content: '#fff red'; background: url(#abc); color: var(--red, #f00); --red-500: currentColor; border: red-500; animation: bad; color: #ff0000foo; }", "");
    check_css("red:blue\n{ content: red-500; }", "");
    check_css(".x { color: var(--red, #f00", "");
    check_css("#abc:hover { color: red; /* red is a keyword; #abcd is explicit */ }", "red|#abcd");
    check_css(".é {\n --color: oklch(\n63.7% 0.237 25.331\n);\n color: #abc;\n}",
        "oklch(\n63.7% 0.237 25.331\n)|#abc");
    check_css(".x { content: \"escaped \\\" #abc\"; color: blue; }", "blue");
    check_css(".x { animation-name: red; font-family: blue; border-style: red; background: red; border: 1px solid blue; outline-color: green; --custom: purple; fill: orange; box-shadow: 0 0 2px teal; background-image: linear-gradient(red, blue); filter: drop-shadow(0 0 2px navy); }",
        "red|blue|green|purple|orange|teal|red|blue|navy");
    check_css(".x { extension: #f00 rgb(0 0 255); }", "#f00|rgb(0 0 255)");
    check_css(".x { color/*comment*/: #f00; background/**/: blue; co/**/lor: #0f0; }", "#f00|blue");
    assert(tui::parse_css_color("#ff000080", 0xff) == 0x80007f);
    assert(tui::parse_css_color("#f008", 0x0000ff) == 0x880077);
    assert(tui::parse_css_color("transparent", 0x234567) == 0x234567);
    assert(tui::parse_css_color("oklch(63.7% 0.237 25.331)") == 0xfb2c36);
    assert(tui::parse_css_color("hwb(240 0% 0%)") == 0x0000ff);
    assert(tui::parse_css_color("hsl(120deg 100% 50%)") == 0x00ff00);
    assert(tui::parse_css_color("rgba(0,255,255,0.5)", 0xff0000) == 0x808080);
    for c in tui::CSS_COLORS { assert(tui::parse_css_color(c.name) == c.rgb); }
}

fn test_display() {
    var f = tui::Frame {};
    var doc = tui::Markdown {};
    var view = tui::Viewport {};
    let text = "color: red;";
    let ranges: hx::Range[1] = [hx::range(0, 1)];
    for swatches in [false, true] {
        for values in [false, true] {
            tui::begin_frame(f, 50, 5, "default");
            let opts = tui::Options { line_numbers: false, color_swatches: swatches, color_values: values, .. };
            tui::document_color(f, 7, 10, 1.0, 0.0, 0.0, 1.0);
            tui::draw_view(f, tui::rect(0, 0, 50, 4), view, text, ranges, 0, "a.css", editor::Mode.Normal, false, true, opts);
            var row: u8[>..] = [];
            tui::snapshot(f, tui::rect(0, 0, 50, 1), row);
            assert((find(row, "■ ") >= 0) == swatches);
            assert(f.colors.len == 0);
            let col = view.gutter + 7;
            let at = col + (if swatches { 2 } else { 0 });
            if swatches { assert(tui::cell_at(f, col, 0).style.fg == 0xff0000); }
            assert((tui::cell_at(f, at, 0).style.bg == 0xff0000) == values);
            tui::parse_markdown(doc, f.theme, "```css\ncolor: red;\n```", swatches, values);
            assert(doc.text == (if swatches { "color: ■ red;" } else { text }));
            var red = false;
            for span in doc.spans { if span.style.bg == 0xff0000 { red = true; } }
            assert(red == values);
            tui::parse_markdown(doc, f.theme, "`#abc`", swatches, values);
            assert(doc.text == (if swatches { "■ #abc" } else { "#abc" }));
        }
    }
}
