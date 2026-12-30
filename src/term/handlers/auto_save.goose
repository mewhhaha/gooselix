// helix-term/src/handlers/auto_save.rs. The terminal poll loop owns the
// deadline. Changes move it forward, leaving insert mode never delays it.
namespace editor;
import os;
import view.document;
import view.editor;
import view.files;

fn auto_save(e: Editor&, focus_lost: bool) -> bool {
    if focus_lost {
        if !e.config.auto_save { return false; }
    } else {
        if !e.config.save_after_delay || e.save_due < 0 || e.mode == Mode.Insert ||
           clock_ns() < e.save_due { return false; }
    }
    // Never force an overwrite, format on a timer or assign scratch paths.
    let ok = save_all(e,false,false,false,false,true);
    e.save_due = -1;
    return !ok || e.saved_docs.len > 0;
}

fn save_timeout(e: const Editor&, maximum: i64) -> i64 {
    if !e.config.save_after_delay || e.mode == Mode.Insert || e.save_due < 0 { return maximum; }
    return clamp((e.save_due-clock_ns()+999999)/1000000,0,maximum);
}
