// Port of helix-view/src/info.rs and helix-term/src/ui/info.rs.
namespace tui;
import std;
import term.commands.static;
import term.keymap.default;
import tui.widgets.borders;
import tui.widgets.paragraph;

fn info(f: Frame&, title: const u8[:], body: const u8[:]) {
    var rows: TextLine[>..] = [];
    item_lines(body,rows);
    var width = text_width(title);
    for row in rows { width = max(width,text_width(body[row.start..row.end])); }
    let available = clip_bottom(f.bounds,2);
    let w = min(available.width,width + 4);
    let h = min(available.height,rows.len + 2);
    if w < 4 || h < 3 { return; }
    let a = rect(right(available) - w,bottom(available) - h,w,h);
    let base = themed(f,"ui.popup.info");
    let content = bordered(f,a,title,base,base);
    let spans: Highlight[0] = [];
    paragraph(f,inner(content,Margin { horizontal: 1, .. }),body,rows,0,
        patch(base,get_style(f.theme,"ui.text.info")),spans);
}

fn binding_label(binding: keys::Binding) -> const u8[:] {
    if binding.title.len != 0 { return binding.title; }
    for cmd in keys::COMMANDS { if cmd.name == binding.command { return cmd.doc; } }
    binding.command
}

fn effective_key(binding: keys::Binding, mode: const u8[:]) -> bool {
    if binding.mode == mode { return true; }
    if mode != "select" || binding.mode != "normal" { return false; }
    for other in keys::BINDINGS {
        if other.mode == mode && other.key == binding.key && other.prefix == binding.prefix { return false; }
    }
    true
}

fn key_info(f: Frame&, mode: const u8[:], prefix: const u8[:]) {
    if prefix.len == 0 { return; }
    let split_at = rfind(prefix, " ");
    let parent: const u8[:] = if split_at < 0 { "" } else { prefix[..split_at] };
    let name = prefix[split_at + 1..];
    var title: u8[>..] = [];
    var indexes: i64[>..] = [];
    var width = 0;
    for b, i in keys::BINDINGS {
        if b.prefix == parent && b.key == name && effective_key(b,mode) {
            title.append(b.title);
        }
        if b.prefix != prefix || !effective_key(b,mode) { continue; }
        indexes.push(i);
        width = max(width,text_width(b.key));
    }
    if indexes.len == 0 { return; }
    var body: u8[>..] = [];
    for i in indexes {
        let b = keys::BINDINGS[i];
        body.append(b.key);
        for _ in width + 2 - text_width(b.key) { body.push(' '); }
        body.append(binding_label(b));
        body.push('\n');
    }
    info(f,title,body);
}
