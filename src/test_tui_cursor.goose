import os;
import binary;
import tui.backend.deflate;
import term.ui.editor;
import tui.backend.kitty;
import core.selection;
import term.ui.cursor_graphics;
import term.ui.info;

fn test_geometry() {
    var g = tui::CursorGraphics {};
    let o = tui::Options { cursor_smear: true, cell_width: 8, cell_height: 16, .. };
    let bounds = tui::rect(0, 0, 80, 40);
    let a = tui::cursor_target(o, bounds, 3, 4, tui::CursorShape.Block, 1, 0x3388cc);
    let b = tui::cursor_target(o, bounds, 37, 8, tui::CursorShape.Block, 1, 0x3388cc);
    assert(tui::observe(g, a, 0));
    assert(tui::cursor_frame(g, 0) == tui::rect(24, 64, 8, 16));
    assert(g.pixels.len == 128 && g.pixels[0] == 0xffcc8833);
    assert(tui::observe(g, b, 1));
    assert(tui::animation_end(g) == 120000001);
    for i in 121 {
        let r = tui::cursor_frame(g, 1+i*1000000);
        assert(tui::area(r) > 0 && g.pixels.len == tui::area(r));
    }
    assert(tui::cursor_frame(g, 120000001) == b.pixels);
    let rev = tui::cursor_target(o, bounds, 0, 9, tui::CursorShape.Block, 2, tui::INDEXED+9);
    let at = 42000000;
    let mid = tui::corners(g, at);
    assert(tui::observe(g, rev, at));
    let retargeted = tui::corners(g, at);
    for i in 4 { assert(tui::distance(mid.points[i], retargeted.points[i]) < 0.00001); }
    assert(rev.rgb == 0xff0000 && rev.pixels.width == 16);
    let bar = tui::cursor_target(o, bounds, 2, 1, tui::CursorShape.Bar, 1, tui::INDEXED+245);
    let line = tui::cursor_target(o, bounds, 1, 1, tui::CursorShape.Underline, 2, tui::INDEXED+27);
    assert(bar.pixels == tui::rect(16, 16, 1, 16) && bar.rgb == 0x8a8a8a);
    assert(line.pixels == tui::rect(8, 30, 16, 2) && line.rgb == 0x005fff);
    assert(tui::observe(g, bar, at));
    assert(g.started == -1);
    var huge = o;
    huge.cell_width = 512;
    huge.cell_height = 512;
    huge.smear_max_distance = 256;
    let edge = tui::cursor_target(huge, bounds, 79, 39, tui::CursorShape.Block, 2, 0);
    assert(tui::observe(g, edge, 0));
    let target = tui::cursor_target(huge, bounds, 0, 0, tui::CursorShape.Block, 1, 0);
    assert(tui::observe(g, target, 1));
    let extent = tui::raster_bounds(g.from, tui::pixel_bounds(target.context));
    assert(tui::area(tui::union(extent, target.pixels)) <= tui::MAX_FRAME_PIXELS);
    assert(tui::cursor_target(huge, bounds, 0, 0, tui::CursorShape.Block, 2, 0).rgb < 0);
    huge.cell_width = 513;
    assert(tui::cursor_target(huge, bounds, 0, 0, tui::CursorShape.Block, 1, 0).rgb < 0);
}

fn terminal_versions() {
    for version in ["1.4.0", "1.4.0+build", "1.4.1-arch1.0", "1.10.0", "2.0.0"] {
        assert(kitty::supports_playback("xterm-ghostty", "ghostty", version));
    }
    for version in ["1.3.1", "1.4.0-dev", "1.4.0-rc.2", "1.4.0-arch", "1.4", "1.4.0.1", ""] {
        assert(!kitty::supports_playback("xterm-ghostty", "", version));
    }
    assert(!kitty::supports_playback("xterm-kitty", "kitty", "2.0.0"));
    assert(!kitty::supports_playback("xterm-ghostty", "tmux", "2.0.0"));
}

fn protocol(dump: bool) {
    var g = tui::CursorGraphics { image_id: 104, .. };
    let o = tui::Options { cursor_smear: true, cell_width: 12, cell_height: 24, .. };
    let bounds = tui::rect(1, 1, 90, 35);
    let first = tui::cursor_target(o, bounds, 3, 4, tui::CursorShape.Block, 1, 0x3388cc);
    let second = tui::cursor_target(o, bounds, 23, 9, tui::CursorShape.Block, 1, 0x3388cc);
    var out: u8[>..] = [];
    assert(tui::observe(g, first, 0));
    kitty::draw(g, out, 0);
    assert(g.visible && g.next_tick < 0 && find(out, "a=T,t=d") >= 0);
    assert(find(out, ",o=z,") >= 0);
    if dump { write_stdout(out); }
    out.clear();
    assert(tui::observe(g, second, 1000000000));
    g.terminal_playback = true;
    kitty::draw(g, out, 1000000000);
    assert(find(out, "a=t,t=d") >= 0 && find(out, "a=p,i=105") >= 0);
    assert(find(out, "a=f,") >= 0 && find(out, ",c=1,s=2,") >= 0);
    assert(g.visible && g.slot == 1 && g.next_tick == -1 && g.placement_pending);
    tui::start_terminal_playback(g, 1010000000);
    // Presenting another editor frame without placing a new clip
    // must not restart playback.
    tui::start_terminal_playback(g, 1020000000);
    assert(g.started == 1010000000 && !g.placement_pending);
    if dump { write_stdout(out); }
    out.clear();
    g.compress = false;
    g.terminal_playback = false;
    kitty::draw(g, out, 1040000000);
    assert(find(out, ",o=z,") < 0 && find(out, ",m=1;") >= 0 && g.next_tick > 1040000000);
    if dump { write_stdout(out); }
    out.clear();
    kitty::clear(g, out);
    assert(!g.visible && g.next_tick < 0);
    assert(find(out, "d=I,i=104") >= 0 && find(out, "d=I,i=105") >= 0);
    if dump { write_stdout(out); }
}

fn frames() {
    var frame = tui::Frame {};
    // Avoid environment-dependent playback selection in a deterministic test.
    frame.graphics.image_id = 100;
    var view = tui::Viewport {};
    let o = tui::Options { cursor_smear: true, cell_width: 10, cell_height: 20, .. };
    var out: u8[>..] = [];
    let line = "one two three four five";
    for i in 3 {
        let start = if i == 0 { 0 } else { 14 };
        let selection: hx::Range[1] = [hx::range(start, start+1)];
        tui::begin_frame(frame, 40, 9, "default");
        tui::draw_view(frame, tui::rect(0, 0, 40, 8), view, line, selection, 0, "a", editor::Mode.Normal, false, true, o);
        out.clear();
        tui::end_frame(frame, out);
        if i == 0 { assert(find(out, "\x1b_Ga=T") >= 0 && tui::animation_timeout(frame) < 0); }
        if i == 1 {
            assert(frame.graphics.next_tick >= 0 && tui::animation_timeout(frame) >= 0);
            let stop = tui::animation_end(frame.graphics);
            out.clear();
            tui::animate_at(frame, out, stop);
            assert(tui::animation_timeout(frame) < 0 && find(out, "\x1b_Ga=T") >= 0);
        }
        if i == 2 { assert(out.len == 0); }
    }
    tui::clear_graphics(frame, out);
    assert(find(out, "a=d,d=I") >= 0);
}

// application/cursor_smear_tests.rs: preserving the origin across prefix
// help, jumping beyond scrolloff, and scrolling below a stationary cursor.
fn scrolling() {
    var f = tui::Frame {};
    f.graphics.image_id = 100;
    var opts = tui::Options { cursor_smear: true, cell_width: 10, cell_height: 20, .. };
    opts.revision = 82;
    opts.diagnostic_view = 1;
    opts.scrolloff = 3;
    var text: u8[>..] = [];
    for _ in 20 { text.append("word\n"); }
    var vp = tui::Viewport {};
    var out: u8[>..] = [];
    for pos, i in [3, 3, 0, 35, 35, 35] {
        tui::begin_frame(f, 120, 10, "default");
        if i == 4 { vp.top += 1; opts.follow_cursor = false; }
        tui::draw_view(f, tui::rect(0, 0, 120, 9), vp, text, [hx::point(pos)], 0, "a", editor::Mode.Normal, false, true, opts);
        assert(f.cursor_target.source == pos);
        if i == 1 {
            tui::key_info(f, editor::Mode.Normal, "g");
            assert(f.cursor_target.paused && f.render_hits > 0);
            assert(tui::cell_at(f, f.cursor.x, f.cursor.y).style == f.cursor_target.ordinary);
        }
        out.clear();
        tui::end_frame(f, out);
        if i == 0 { assert(f.graphics.visible && f.graphics.started < 0); }
        if i == 1 {
            assert(!f.graphics.visible && f.graphics.target.source == 3 && f.graphics.next_tick < 0);
            assert(find(out, "a=d,d=I") >= 0);
        }
        if i == 2 || i == 3 {
            assert(f.graphics.visible && f.graphics.started >= 0 && f.graphics.next_tick >= 0);
            if i == 3 { assert(vp.top > 0); }
        }
        if i == 4 {
            assert(f.graphics.visible && f.graphics.started < 0 && f.graphics.next_tick < 0);
            assert(find(out, "a=T,t=d") >= 0);
        }
        if i == 5 { assert(out.len == 0); }
    }
}

// Feed explicit timestamps to the same observation and rasterization
// functions used by the terminal. Each input line starts a new animation.
fn sample_frames() {
    var data: u8[>..] = [];
    read_stdin(data);
    var out: u8[>..] = [];
    var fields: i64[>..] = [];
    for line in split(data, '\n') {
        if line.len == 0 { continue; }
        fields.clear();
        for word in split(line, ' ') {
            let value, ok = parse_int(word);
            assert(ok);
            fields.push(value);
        }
        let o = tui::Options { cursor_smear: true, smear_duration: fields[3],
            smear_frame_rate: fields[4], smear_max_distance: fields[5], cell_width: fields[0], cell_height: fields[1], .. };
        let kind = [tui::CursorShape.Block, tui::CursorShape.Bar, tui::CursorShape.Underline][fields[2]];
        let bounds = tui::rect(fields[6], fields[7], fields[8], fields[9]);
        var g = tui::CursorGraphics {};
        var i = 10;
        while i < fields.len {
            let ns = fields[i];
            let x = fields[i+1];
            let y = fields[i+2];
            if x >= 0 {
                let t = tui::cursor_target(o, bounds, x, y, kind, fields[i+3], 0x3388cc);
                let _ = tui::observe(g, t, ns);
            } else if x == -2 {
                // Capture an entire terminal-managed clip. Field y is the
                // instant the last placement byte reaches the terminal.
                out.clear();
                g.image_id = 104;
                g.terminal_playback = true;
                kitty::draw(g, out, ns);
                print(out.len);
                write_stdout(out);
                tui::start_terminal_playback(g, y);
            } else {
                let r = tui::cursor_frame(g, ns);
                out.clear();
                format(out, r.x, " ", r.y, " ", r.width, " ", r.height, "\n");
                write_stdout(out);
                if tui::area(r) > 0 { write_stdout(bytes_of(g.pixels)); }
            }
            i += 4;
        }
    }
}

fn compressed_samples() {
    var data: u8[>..] = [];
    read_stdin(data);
    var out: u8[>..] = [];
    var at = 0;
    while at < data.len {
        let n = binary::u32le(data, at) as i64;
        at += 4;
        out.clear();
        kitty::compress_rgba(data[at..at+n], out);
        print(out.len);
        write_stdout(out);
        at += n;
    }
}

fn main() {
    var mode: u8[>..] = [];
    if arg_count() > 1 { arg(1, mode); }
    if mode == "compress" { compressed_samples(); return; }
    if mode == "samples" { sample_frames(); return; }
    if arg_count() > 1 { protocol(true); return; }
    test_geometry();
    terminal_versions();
    protocol(false);
    frames();
    scrolling();
    print("Cursor tests passed");
}
