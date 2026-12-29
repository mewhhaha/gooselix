// Port of helix-tui/src/backend/kitty.rs. The editor sends RGBA directly,
// split at 3072 bytes for the protocol's 4096-byte base64 limit. Save and
// restore the normal cursor around each placement.
namespace kitty;
import os;
import base64;
import platform.linux;
import term.ui.cursor_graphics;
import view.graphics;

fn delete_image(out: u8[>..]&, id: i64) {
    format(out,"\x1b_Ga=d,d=I,i=",id,",q=2;\x1b\\");
}

fn clear(g: tui::CursorGraphics&, out: u8[>..]&) {
    if g.visible {
        delete_image(out,g.image_id);
        delete_image(out,g.image_id+1);
    }
    g.visible = false;
    g.target = tui::CursorTarget {};
    g.started = -1;
    g.next_tick = -1;
    g.rgba.clear();
}

fn write_rgba(out: u8[>..]&, data: const u8[:], frame: bool) {
    var p = 0;
    while p < data.len {
        let end = min(data.len,p+3072);
        if p > 0 { out.append(if frame { "\x1b_Ga=f,m=" } else { "\x1b_Gm=" }); }
        else { out.append(",m="); }
        out.append(if end < data.len { "1;" } else { "0;" });
        base64::encode(out,data[p..end]);
        out.append("\x1b\\");
        p = end;
    }
}

fn position(out: u8[>..]&, area: tui::Rect, context: tui::CursorContext) {
    format(out,"\x1b7\x1b[",area.y/context.cell_height+1,";",area.x/context.cell_width+1,"H");
}

fn draw_image(g: tui::CursorGraphics&, area: tui::Rect, out: u8[>..]&) {
    let c = g.target.context;
    position(out,area,c);
    format(out,"\x1b_Ga=T,t=d,f=32,i=",g.image_id+g.slot,",p=1,s=",area.width,",v=",area.height,
        ",X=",area.x%c.cell_width,",Y=",area.y%c.cell_height,",z=-1,C=1,q=2");
    write_rgba(out,g.rgba,false);
    out.append("\x1b8");
    g.visible = true;
}

fn draw(g: tui::CursorGraphics&, out: u8[>..]&, now: i64) {
    if g.target.rgb < 0 { clear(g,out); return; }
    if g.image_id <= 0 { g.image_id = max(1,(unix::hx_pid()*0x9e3779b9+1) & 0x7fffffff); }
    let area = tui::cursor_frame(g,now);
    if tui::area(area) == 0 { clear(g,out); return; }
    draw_image(g,area,out);
    let finish = tui::animation_end(g);
    if now < finish {
        g.next_tick = min(finish,now + 1000000000/g.target.context.frame_rate);
    } else {
        g.started = -1;
        g.next_tick = -1;
    }
}
