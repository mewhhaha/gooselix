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
    var choices: TextLine[>..] = [];
    var widths: i64[>..] = [];
    menu_metrics(f,options,choices,widths);
    if choices.len == 0 { return; }
    let room = min(80,max(1,min(a.width-4,a.width*80/100)));
    var rows: TextLine[>..] = [];
    let message_width = plain_layout(message,room,rows);
    let width = min(a.width,message_width+4);
    let menu_height = min(choices.len,min(10,max(1,a.height-3)));
    let height = min(a.height,rows.len+2+menu_height);
    let x = a.x+a.width/2-width/2;
    let y = a.y+a.height/2-height/2;
    let box = rect(x,y,width,height-menu_height);
    if box.height > 0 {
        let contents = bordered(f,box,"",f.base,f.base);
        let text = if contents.width > 2 { clip_left(clip_right(contents,1),1) } else { contents };
        plain_text(f,text,message,rows,f.base);
    }
    let menu_area = rect(x,bottom(box),width,menu_height);
    menu_rows(f,menu_area,options,choices,widths,clamp(selected,0,choices.len-1),menu_border());
}

fn workspace_trust(f: Frame&, selected: i64) {
    let message = "Trust this workspace?\n\nTrusted workspaces may load local Helix config files (`.helix/*`) and auto-start language servers. Both can execute arbitrary code. Only trust workspaces whose contents you have inspected.";
    select_dialog(f,message,"Trust\nNever",selected);
}
