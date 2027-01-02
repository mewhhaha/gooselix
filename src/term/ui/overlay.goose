// Port of helix-term/src/ui/overlay.rs.
namespace tui;
import std;
import view.graphics;

fn clip_relative(r: Rect, percent_x: i64, percent_y: i64) -> Rect {
    let width = r.width * clamp(percent_x, 0, 100) / 100;
    let height = r.height * clamp(percent_y, 0, 100) / 100;
    rect(r.x + (r.width - width) / 2, r.y + (r.height - height) / 2, width, height)
}

fn overlaid(bounds: Rect) -> Rect {
    let percent = if bounds.width < 200 { 100 } else { 90 };
    clip_relative(clip_bottom(bounds, 2), percent, percent)
}
