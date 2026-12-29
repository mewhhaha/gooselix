import std;
import term.ui.cursor_graphics;

fn main() {
    var g = tui::CursorGraphics {};
    let o = tui::Options { cursor_smear: true, cell_width: 8, cell_height: 16, .. };
    let bounds = tui::rect(0,0,80,40);
    let a = tui::cursor_target(o,bounds,3,4,tui::BLOCK,1,0x3388cc);
    let b = tui::cursor_target(o,bounds,37,8,tui::BLOCK,1,0x3388cc);
    assert(tui::observe(g,a,0));
    assert(tui::cursor_frame(g,0) == tui::rect(24,64,8,16));
    assert(g.rgba.len == 512 && g.rgba[0] == 0x33 && g.rgba[3] == 255);
    assert(tui::observe(g,b,1));
    assert(tui::animation_end(g) == 120000001);
    for i in 121 {
        let r = tui::cursor_frame(g,1+i*1000000);
        assert(tui::area(r) > 0 && g.rgba.len == tui::area(r)*4);
    }
    assert(tui::cursor_frame(g,120000001) == b.pixels);
    print("Cursor tests passed");
}
