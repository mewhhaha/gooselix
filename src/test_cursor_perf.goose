// Compare raster work, preparing a timed frame, and encoding a full
// terminal-managed clip for the same motion and cell dimensions.
import os;
import std;
import term.ui.cursor_graphics;
import tui.backend.kitty;

fn measure(label: const u8[:], w: i64, h: i64, x: i64, y: i64, cells: i64, count: i64) {
    let opts = tui::Options { cursor_smear: true, smear_max_distance: 120, cell_width: w, cell_height: h, .. };
    let bounds = tui::rect(0, 0, 180, 60);
    let origin = tui::cursor_target(opts, bounds, 2, 2, tui::CursorShape.Block, cells, 0x3388cc);
    let target = tui::cursor_target(opts, bounds, x, y, tui::CursorShape.Block, cells, 0x3388cc);
    var out: u8[>..] = [];
    var g = tui::CursorGraphics { image_id: 104, .. };
    var samples = 0;
    for op in ["raster", "timed", "clip"] {
        g.terminal_playback = op == "clip";
        var best = 10000000000;
        var bytes = 0;
        for round in 3 {
            var size = 0;
            let start = clock_ns();
            for i in count {
                g.started = -1;
                g.target = origin;
                let _ = tui::observe(g, target, 0);
                out.clear();
                if op == "raster" {
                    let r = tui::cursor_frame(g, (i%8)*15000000);
                    size += tui::area(r)*4;
                } else {
                    kitty::draw(g, out, if op == "clip" { 0 } else { (i%8)*15000000 });
                    size += out.len;
                }
            }
            let elapsed = clock_ns()-start;
            if round > 0 { assert(size == bytes); }
            bytes = size;
            best = min(best, elapsed);
        }
        print(label, " ", op, " ", best/count, " ns ", bytes/count, " bytes");
        samples += bytes;
    }
    assert(samples > 0);
}

fn main() {
    measure("adjacent", 9, 18, 3, 2, 1, 240);
    measure("word", 12, 24, 16, 2, 1, 120);
    measure("diagonal", 12, 24, 55, 18, 1, 40);
    measure("horizontal", 20, 42, 110, 2, 2, 32);
    measure("large", 36, 72, 178, 58, 2, 12);
}
