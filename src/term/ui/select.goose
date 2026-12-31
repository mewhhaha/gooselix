// Port of helix-term/src/ui/select.rs. A modal has a centered message
// box and a menu directly underneath, with its first choice selected.
namespace tui;
import std;
import term.ui.menu;
import term.ui.text;

fn select_dialog(f: Frame&, message: const u8[:], options: const u8[:], selected: i64 = 0) {
    let a = f.bounds;
    if area(a) == 0 { return; }
    // Code actions are a Popup<Menu> at the cursor with no message box.
    // The menu itself manages overflow, as it does for completions.
    if message.len == 0 {
        let _ = menu(f,options,selected);
        return;
    }
    menu_metrics(f,options);
    if f.menu_items.len == 0 { return; }
    let room = min(80,max(1,min(a.width-4,a.width*80/100)));
    // As in Helix, the box fits the length of a paragraph. The last line can
    // be cut off if word wrapping needs one more.
    let message_width, message_height = text_required_size(message,room);
    let width = min(a.width,message_width+4);
    let menu_height = min(f.menu_items.len,min(10,max(1,a.height-3)));
    let height = min(a.height,message_height+2+menu_height);
    let x = a.x+a.width/2-width/2;
    let y = a.y+a.height/2-height/2;
    let box = rect(x,y,width,height-menu_height);
    if box.height > 0 {
        let contents = bordered(f,box,"",f.base,f.base);
        let text = if contents.width > 2 { clip_left(clip_right(contents,1),1) } else { contents };
        var rows: TextLine[>..] = [];
        let _ = plain_layout(message,text.width,rows);
        plain_text(f,text,message,rows,f.base);
    }
    let menu_area = rect(x,bottom(box),width,menu_height);
    menu_rows(f,menu_area,options,f.menu_columns,clamp(selected,0,f.menu_items.len-1),menu_border());
}

fn workspace_trust(f: Frame&, selected: i64) {
    let message = "Trust this workspace?\n\nTrusted workspaces may load local Helix config files (`.helix/*`) and auto-start language servers. Both can execute arbitrary code. Only trust workspaces whose contents you have inspected.";
    select_dialog(f,message,"Trust\nNever",selected);
}
