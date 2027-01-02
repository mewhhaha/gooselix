// Port of helix-tui/src/backend/kitty.rs. The editor sends RGBA directly,
// split at 3072 bytes for the protocol's 4096-byte base64 limit. Save and
// restore the normal cursor around each placement.
namespace kitty;
import os;
import base64;
import platform.linux;
import term.ui.cursor_graphics;
import view.graphics;
import tui.backend.deflate;

const MAX_ANIMATION_BYTES = 4194304;
const MAX_ANIMATION_FRAMES = 64;

fn version_part(text: const u8[:]) -> i64 {
    var value = 0;
    if text.len == 0 { return -1; }
    for ch in text {
        if !ascii::is_digit(ch) { return -1; }
        value = value*10 + ch - '0';
        if value > 4294967295 { return -1; }
    }
    value
}

fn supports_playback(term: const u8[:], program: const u8[:], version: const u8[:]) -> bool {
    if program != "ghostty" && !(program.len == 0 && term == "xterm-ghostty") { return false; }
    let full, _, _ = split_once(version, '+');
    let release, suffix, extra = split_once(full, '-');
    if extra {
        if !starts_with(suffix, "arch") || suffix.len <= 4 { return false; }
        for part in split(suffix[4..], '.') { if version_part(part) < 0 { return false; } }
    }
    let first, rest, a = split_once(release, '.');
    let second, patch, b = split_once(rest, '.');
    if !a || !b || version_part(patch) < 0 { return false; }
    let major = version_part(first);
    let minor = version_part(second);
    return minor >= 0 && (major > 1 || (major == 1 && minor >= 4));
}

fn initialize(g: tui::CursorGraphics&) {
    if g.image_id > 0 { return; }
    g.image_id = max(1, (unix::hx_pid()*0x9e3779b9+1) & 0x7fffffff);
    var term: u8[>..] = [];
    var program: u8[>..] = [];
    var version: u8[>..] = [];
    let _ = env("TERM", term);
    let _ = env("TERM_PROGRAM", program);
    let _ = env("TERM_PROGRAM_VERSION", version);
    g.terminal_playback = supports_playback(term, program, version);
    // Older Ghostty builds require raw RGBA. 1.4 replaces its zlib decoder.
    g.compress = g.terminal_playback || (term != "xterm-ghostty" && program != "ghostty");
}

fn delete_image(out: u8[>..]&, id: i64) {
    format(out, "\x1b_Ga=d,d=I,i=", id, ",q=2;\x1b\\");
}

fn clear(g: tui::CursorGraphics&, out: u8[>..]&) {
    if g.visible {
        delete_image(out, g.image_id);
        delete_image(out, g.image_id+1);
    }
    g.visible = false;
    g.placement_pending = false;
    g.target = tui::CursorTarget {};
    g.started = -1;
    g.next_tick = -1;
    g.pixels.clear();
}

fn write_chunks(out: u8[>..]&, data: const u8[:], frame: bool) {
    var p = 0;
    while p < data.len {
        let end = min(data.len, p+3072);
        if p > 0 { out.append(if frame { "\x1b_Ga=f,m=" } else { "\x1b_Gm=" }); }
        else { out.append(",m="); }
        out.append(if end < data.len { "1;" } else { "0;" });
        base64::encode(out, data[p..end]);
        out.append("\x1b\\");
        p = end;
    }
}

fn write_rgba(out: u8[>..]&, data: const u8[:], frame: bool, compress: bool) {
    if compress {
        var encoded: u8[>..] = [];
        compress_rgba(data, encoded);
        if encoded.len < data.len {
            out.append(",o=z");
            write_chunks(out, encoded, frame);
            return;
        }
    }
    write_chunks(out, data, frame);
}

fn position(out: u8[>..]&, area: tui::Rect, context: tui::CursorContext) {
    format(out, "\x1b7\x1b[", area.y/context.cell_height+1, ";", area.x/context.cell_width+1, "H");
}

fn draw_image(g: tui::CursorGraphics&, area: tui::Rect, out: u8[>..]&) {
    let c = g.target.context;
    position(out, area, c);
    format(out, "\x1b_Ga=T,t=d,f=32,i=", g.image_id+g.slot, ",p=1,s=", area.width, ",v=", area.height,
        ",X=", area.x%c.cell_width, ",Y=", area.y%c.cell_height, ",z=-1,C=1,q=2");
    write_rgba(out, bytes_of(g.pixels), false, g.compress);
    out.append("\x1b8");
    g.visible = true;
}

// Sample a bounded clip for terminals that can advance their own clock.
// The root image is a full canvas. Subsequent frames use replacement
// rectangles with transparent margins instead of resending the full area.
fn animation(g: tui::CursorGraphics&, out: u8[>..]&, now: i64, finish: i64) -> bool {
    let ctx = g.target.context;
    let corners = tui::corners(g, now);
    let from = tui::raster_bounds(corners, tui::pixel_bounds(ctx));
    let canvas = tui::union(from, g.target.pixels);
    let bytes = tui::area(canvas)*4;
    if bytes <= 0 || bytes > MAX_ANIMATION_BYTES/2 { return false; }
    let ms = max(1, (finish-now+999999)/1000000);
    let requested = (ms*ctx.frame_rate + 999)/1000 + 1;
    let count = min(requested, min(MAX_ANIMATION_FRAMES, MAX_ANIMATION_BYTES/bytes));
    if count < 2 { return false; }
    let steps = count-1;
    let id = g.image_id+1-g.slot;
    // Freeze the remaining motion at this sample. Generating the clip
    // must not advance the interpolation used for the next key press.
    let old_start = g.started;
    let old_from = g.from;
    let old_durations = g.durations;
    let elapsed = max(0, now-old_start);
    g.from = corners;
    g.started = now;
    for &duration in g.durations { duration = max(0, duration-elapsed); }
    let mark = out.len;
    delete_image(out, id);
    var root: u32[>..] = [];
    for i in count {
        let time_ms = ms*i/steps;
        let gap = max(1, ms*(i+1)/steps-time_ms);
        let frame = tui::cursor_frame(g, now+time_ms*1000000);
        if tui::area(frame) == 0 || tui::intersection(frame, canvas) != frame {
            out.pop_n(out.len-mark);
            g.from = old_from;
            g.started = old_start;
            g.durations = old_durations;
            return false;
        }
        let x = frame.x-canvas.x;
        let y = frame.y-canvas.y;
        if i == 0 {
            root.resize(tui::area(canvas), 0);
            for row in frame.height {
                let offset = (y+row)*canvas.width+x;
                let start = row*frame.width;
                root[offset..offset+frame.width].copy_from(g.pixels[start..start+frame.width]);
            }
            format(out, "\x1b_Ga=t,t=d,f=32,i=", id, ",s=", canvas.width, ",v=", canvas.height, ",N=1,q=2");
            write_rgba(out, bytes_of(root), false, g.compress);
            format(out, "\x1b_Ga=a,i=", id, ",r=1,z=", gap, ",q=2;\x1b\\");
        } else {
            format(out, "\x1b_Ga=f,t=d,f=32,i=", id, ",s=", frame.width, ",v=", frame.height,
                   ",x=", x, ",y=", y, ",X=1,Y=0,z=", gap, ",N=1,q=2");
            write_rgba(out, bytes_of(g.pixels), true, g.compress);
        }
        if g.started < 0 { break; }
    }
    position(out, canvas, ctx);
    format(out, "\x1b_Ga=p,i=", id, ",p=1,X=", canvas.x%ctx.cell_width, ",Y=", canvas.y%ctx.cell_height,
           ",z=-1,C=1,q=2;\x1b\\\x1b_Ga=a,i=", id, ",c=1,s=2,q=2;\x1b\\\x1b8");
    delete_image(out, g.image_id+g.slot);
    g.slot = 1-g.slot;
    g.placement_pending = g.started >= 0;
    g.visible = true;
    g.next_tick = -1;
    true
}

fn draw(g: tui::CursorGraphics&, out: u8[>..]&, now: i64) {
    g.placement_pending = false;
    if g.target.rgb < 0 { clear(g, out); return; }
    if g.target.paused {
        let origin = g.target;
        clear(g, out);
        g.target = origin;
        return;
    }
    initialize(g);
    let finish = tui::animation_end(g);
    if g.terminal_playback && now < finish && animation(g, out, now, finish) { return; }
    let area = tui::cursor_frame(g, now);
    if tui::area(area) == 0 { clear(g, out); return; }
    draw_image(g, area, out);
    if now < finish && g.started >= 0 {
        g.next_tick = min(finish, now + 1000000000/g.target.context.frame_rate);
    } else {
        g.started = -1;
        g.next_tick = -1;
    }
}
